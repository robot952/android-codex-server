import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:codex_remote/src/agent/agent_connection_manager.dart';
import 'package:codex_remote/src/agent/claude_code_bootstrap.dart';
import 'package:codex_remote/src/agent/codex_protocol.dart';
import 'package:codex_remote/src/agent/codex_version_catalog.dart';
import 'package:codex_remote/src/agent/npm_version_catalog.dart';
import 'package:codex_remote/src/agent/remote_agent_client.dart';
import 'package:codex_remote/src/agent/remote_bootstrap.dart';
import 'package:codex_remote/src/agent/remote_version_catalog.dart';
import 'package:codex_remote/src/app/app_controller.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/persistence/profile_store.dart';
import 'package:codex_remote/src/domain/conversation_deep_link.dart';
import 'package:codex_remote/src/platform/background_connection_bridge.dart';
import 'package:codex_remote/src/platform/diagnostic_logger.dart';
import 'package:codex_remote/src/platform/local_linux_manager.dart';
import 'package:codex_remote/src/platform/windows_local_server_client.dart';
import 'package:codex_remote/src/ssh/server_connection_manager.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryProfileStore implements ProfileStore {
  _MemoryProfileStore(this.value);

  StoredProfiles value;
  final List<StoredProfiles> writes = [];

  @override
  Future<StoredProfiles> load() async => value;

  @override
  Future<void> save(StoredProfiles value) async {
    this.value = value;
    writes.add(value);
  }
}

class _RecordingDiagnosticLogger extends DiagnosticLogger {
  final records = <String>[];

  @override
  bool get isEnabled => true;

  @override
  Future<bool> initialize() async => true;

  @override
  void info(String tag, String message) {
    records.add('INFO $tag $message');
  }

  @override
  void warn(String tag, String message, [Object? error, StackTrace? stack]) {
    records.add('WARN $tag $message');
  }
}

class _CompressedDiagnosticLogger extends _RecordingDiagnosticLogger {
  final bytes = Uint8List.fromList(
    gzip.encode(utf8.encode('diagnostic test log\n')),
  );

  @override
  Future<Uint8List?> attachmentBytes(String id) async => bytes;
}

class _GatedLoadProfileStore extends _MemoryProfileStore {
  _GatedLoadProfileStore() : super(const StoredProfiles());

  final Completer<StoredProfiles> loadResult = Completer<StoredProfiles>();

  @override
  Future<StoredProfiles> load() => loadResult.future;
}

class _BlockingFirstSaveProfileStore extends _MemoryProfileStore {
  _BlockingFirstSaveProfileStore(super.value);

  final Completer<void> firstSaveStarted = Completer<void>();
  final Completer<void> releaseFirstSave = Completer<void>();
  int saveCalls = 0;
  int activeSaves = 0;
  int maximumActiveSaves = 0;

  @override
  Future<void> save(StoredProfiles value) async {
    final call = ++saveCalls;
    activeSaves++;
    maximumActiveSaves = maximumActiveSaves < activeSaves
        ? activeSaves
        : maximumActiveSaves;
    try {
      if (call == 1) {
        firstSaveStarted.complete();
        await releaseFirstSave.future;
      }
      await super.save(value);
    } finally {
      activeSaves--;
    }
  }
}

class _GatedAgentSelectionStore extends _MemoryProfileStore {
  _GatedAgentSelectionStore(super.value);

  final started = Completer<void>();
  final release = Completer<void>();
  bool armed = false;

  @override
  Future<void> save(StoredProfiles value) async {
    if (armed &&
        value.selectedProfileId == _firstProfile.id &&
        value.profiles
                .firstWhere((profile) => profile.id == _firstProfile.id)
                .activeAgent ==
            AgentKind.codex) {
      armed = false;
      started.complete();
      await release.future;
    }
    await super.save(value);
  }
}

class _FingerprintClient
    implements RemoteServerClient, RemoteServerKeepAliveClient {
  _FingerprintClient({
    this.metrics = const ServerMetrics(),
    this.metricsError,
    this.keepAliveError,
  });

  final Completer<String> fingerprint = Completer<String>();
  final Completer<void> closed = Completer<void>();
  final ServerMetrics metrics;
  final Object? metricsError;
  final Object? keepAliveError;
  bool connected = false;
  int metricsReadCount = 0;
  int keepAliveCount = 0;

  @override
  Future<void> connect(ServerProfile profile) async {
    connected = true;
  }

  @override
  Future<void> disconnect() async {
    connected = false;
    if (!closed.isCompleted) closed.complete();
  }

  @override
  Future<void> get done => closed.future;

  @override
  bool get isConnected => connected;

  @override
  Future<void> keepAlive() async {
    if (!connected) return;
    keepAliveCount++;
    if (keepAliveError case final error?) throw error;
  }

  @override
  Future<String> probeFingerprint(ServerProfile profile) => fingerprint.future;

  @override
  Future<ServerMetrics> readServerMetrics(ServerProfile profile) async {
    metricsReadCount++;
    if (metricsError case final error?) throw error;
    return metrics;
  }

  @override
  SSHClient requireSshClient() => throw UnimplementedError();

  @override
  Future<String> run(
    String command, {
    Duration timeout = const Duration(seconds: 15),
    int maxOutputBytes = 1024 * 1024,
  }) async => '';

  @override
  void close() {
    connected = false;
    if (!closed.isCompleted) closed.complete();
  }
}

class _ReconnectableHost extends _FingerprintClient {
  _ReconnectableHost({super.metrics});

  Completer<void> _connectionDone = Completer<void>();
  int connectCount = 0;

  @override
  Future<void> connect(ServerProfile profile) async {
    connectCount++;
    if (_connectionDone.isCompleted) {
      _connectionDone = Completer<void>();
    }
    connected = true;
  }

  void drop([Object? error]) {
    connected = false;
    if (_connectionDone.isCompleted) return;
    if (error == null) {
      _connectionDone.complete();
    } else {
      _connectionDone.completeError(error, StackTrace.current);
    }
  }

  @override
  Future<void> disconnect() async {
    connected = false;
    if (!_connectionDone.isCompleted) _connectionDone.complete();
  }

  @override
  Future<void> get done => _connectionDone.future;

  @override
  void close() {
    connected = false;
    if (!_connectionDone.isCompleted) _connectionDone.complete();
  }
}

class _GatedConnectHost extends _FingerprintClient {
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<void> connect(ServerProfile profile) async {
    started.complete();
    await release.future;
    await super.connect(profile);
  }
}

class _ChangedFingerprintClient extends _FingerprintClient {
  _ChangedFingerprintClient(this.actualFingerprint, this.connectFingerprints);

  final String actualFingerprint;
  final List<String> connectFingerprints;

  @override
  Future<void> connect(ServerProfile profile) async {
    connectFingerprints.add(profile.hostFingerprint);
    final expected = normalizeSshFingerprint(profile.hostFingerprint);
    if (expected != normalizeSshFingerprint(actualFingerprint)) {
      throw HostKeyMismatchException(expected, actualFingerprint);
    }
    await super.connect(profile);
  }
}

class _AttachmentHost extends _FingerprintClient
    implements RemoteServerAttachmentClient {
  static const remotePath = '/tmp/codex-remote/uploads/notes.txt';

  String? uploadedName;
  Uint8List? uploadedBytes;
  int? uploadedMaxBytes;
  int uploadCalls = 0;

  @override
  Future<String> uploadAttachment(
    String name,
    Uint8List bytes, {
    int maxBytes = maxRemoteAttachmentBytes,
  }) async {
    uploadCalls++;
    uploadedName = name;
    uploadedBytes = Uint8List.fromList(bytes);
    uploadedMaxBytes = maxBytes;
    return remotePath;
  }
}

class _WorkspaceDirectoryRequest {
  _WorkspaceDirectoryRequest(this.path);

  final String? path;
  final Completer<RemoteDirectoryListing> result =
      Completer<RemoteDirectoryListing>();
}

class _WorkspaceHost extends _FingerprintClient
    implements RemoteServerDirectoryClient {
  final List<_WorkspaceDirectoryRequest> directoryRequests =
      <_WorkspaceDirectoryRequest>[];

  @override
  Future<RemoteDirectoryListing> listDirectories(String? path) {
    final request = _WorkspaceDirectoryRequest(path);
    directoryRequests.add(request);
    return request.result.future;
  }
}

class _FakeLocalLinuxRuntime implements LocalLinuxRuntime {
  int startCalls = 0;
  int stopCalls = 0;
  int uninstallCalls = 0;

  @override
  Future<LocalLinuxInstance> ensureStarted() async {
    startCalls++;
    return _localLinuxInstance;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<void> uninstall() async {
    uninstallCalls++;
  }
}

class _FileManagerListRequest {
  _FileManagerListRequest(this.path);

  final String? path;
  final Completer<RemoteFileListing> result = Completer<RemoteFileListing>();
}

class _FileManagerHost extends _FingerprintClient
    implements RemoteServerFileManagerClient, RemoteServerFileClient {
  final List<_FileManagerListRequest> listRequests =
      <_FileManagerListRequest>[];
  final List<int> uploadedBytes = <int>[];
  String? uploadedDirectory;
  String? uploadedName;
  String? createdDirectory;
  String? createdName;
  String? renamedPath;
  String? renamedName;
  List<String>? deletedPaths;
  List<String>? transferredPaths;
  String? transferDestination;
  RemoteFileTransferMode? transferMode;
  List<Uint8List> downloadChunks = <Uint8List>[];

  @override
  Future<RemoteFileListing> listRemoteFiles(String? path) {
    final request = _FileManagerListRequest(path);
    listRequests.add(request);
    return request.result.future;
  }

  @override
  Future<void> uploadRemoteFile(
    String directory,
    String name,
    Stream<List<int>> chunks, {
    int? declaredSize,
    int maxBytes = maxRemoteFileBytes,
  }) async {
    uploadedDirectory = directory;
    uploadedName = name;
    await for (final chunk in chunks) {
      uploadedBytes.addAll(chunk);
    }
  }

  @override
  Future<int> downloadRemoteFile(
    String path, {
    required Future<void> Function(Uint8List chunk) writeChunk,
    int maxBytes = maxRemoteFileBytes,
  }) async {
    var total = 0;
    for (final chunk in downloadChunks) {
      await writeChunk(chunk);
      total += chunk.length;
    }
    return total;
  }

  @override
  Future<void> createRemoteDirectory(String directory, String name) async {
    createdDirectory = directory;
    createdName = name;
  }

  @override
  Future<void> renameRemoteFile(String path, String newName) async {
    renamedPath = path;
    renamedName = newName;
  }

  @override
  Future<void> deleteRemoteFiles(List<String> paths) async {
    deletedPaths = List<String>.of(paths);
  }

  @override
  Future<void> transferRemoteFiles(
    List<String> paths,
    String destinationDirectory,
    RemoteFileTransferMode mode,
  ) async {
    transferredPaths = List<String>.of(paths);
    transferDestination = destinationDirectory;
    transferMode = mode;
  }
}

class _FailingTurnAgent
    implements
        RemoteAgentClient,
        RemoteAgentTurnClient,
        RemoteAgentKeepAliveClient {
  static const thread = AgentThread(
    id: 'attachment-thread',
    title: 'Attachment test',
    cwd: '/workspace/project',
  );
  static const initialTimeline = <TimelineEntry>[
    TimelineEntry(
      id: 'existing-message',
      kind: TimelineKind.agentMessage,
      text: 'Existing response',
    ),
  ];

  bool connected = false;
  int connectCount = 0;
  int disconnectCount = 0;
  int listModelsCount = 0;
  int listThreadsCount = 0;
  int keepAliveCount = 0;
  int resumeCalls = 0;
  String? startedThreadId;
  String? startedText;
  List<PendingAttachment>? startedAttachments;
  String? startedModel;
  String? startedEffort;
  String? startedSubagentModel;
  ApprovalMode? startedApprovalMode;
  SandboxChoice? startedSandbox;
  String? startedCwd;
  String? interruptedThreadId;
  String? interruptedTurnId;

  @override
  AgentCapabilities get capabilities => const AgentCapabilities(
    models: false,
    archiveThread: false,
    renameThread: false,
    interruptTurn: true,
  );

  @override
  Stream<RemoteAgentEvent> get events => const Stream<RemoteAgentEvent>.empty();

  @override
  bool get isConnected => connected;

  @override
  Future<void> keepAlive() async {
    if (connected) keepAliveCount++;
  }

  @override
  AgentKind get kind => AgentKind.codex;

  @override
  Future<void> connect(ServerProfile profile, RemoteServerClient host) async {
    connectCount++;
    connected = true;
  }

  @override
  Future<void> disconnect() async {
    disconnectCount++;
    connected = false;
  }

  @override
  void close() {
    connected = false;
  }

  @override
  Future<List<AgentModel>> listModels() async {
    listModelsCount++;
    return const <AgentModel>[];
  }

  @override
  Future<AgentThreadPage> listThreads({String? searchTerm}) async {
    listThreadsCount++;
    return const AgentThreadPage(threads: <AgentThread>[thread]);
  }

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    resumeCalls++;
    return const AgentSession(thread: thread, timeline: initialTimeline);
  }

  @override
  Future<AgentTurnsPage> loadOlderTurns({
    required String threadId,
    required String cursor,
    int? subAgentCreatedAt,
  }) async => const AgentTurnsPage(timeline: <TimelineEntry>[]);

  @override
  Future<String> startTurn({
    required String threadId,
    required String text,
    List<PendingAttachment> attachments = const <PendingAttachment>[],
    String? model,
    String? effort,
    String? subagentModel,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
    String? cwd,
  }) async {
    startedThreadId = threadId;
    startedText = text;
    startedAttachments = List<PendingAttachment>.unmodifiable(attachments);
    startedModel = model;
    startedEffort = effort;
    startedSubagentModel = subagentModel;
    startedApprovalMode = approvalMode;
    startedSandbox = sandbox;
    startedCwd = cwd;
    throw StateError('模型暂时不可用');
  }

  @override
  Future<void> interruptTurn({
    required String threadId,
    required String turnId,
  }) async {
    interruptedThreadId = threadId;
    interruptedTurnId = turnId;
  }
}

class _EventAgent extends _FailingTurnAgent {
  final StreamController<RemoteAgentEvent> eventController =
      StreamController<RemoteAgentEvent>.broadcast(sync: true);

  @override
  Stream<RemoteAgentEvent> get events => eventController.stream;

  void emit(RemoteAgentEvent event) => eventController.add(event);

  @override
  void close() {
    super.close();
    unawaited(eventController.close());
  }
}

class _EventSteeringAgent extends _SteeringAgent {
  final StreamController<RemoteAgentEvent> eventController =
      StreamController<RemoteAgentEvent>.broadcast(sync: true);

  @override
  Stream<RemoteAgentEvent> get events => eventController.stream;

  void emit(RemoteAgentEvent event) => eventController.add(event);

  @override
  void close() {
    super.close();
    unawaited(eventController.close());
  }
}

class _SteeringAgent extends _FailingTurnAgent
    implements RemoteAgentSteerClient {
  static const activeThread = AgentThread(
    id: 'active-thread',
    title: 'Active turn',
    cwd: '/workspace/project',
    status: 'active',
    activeTurnId: 'turn-running',
  );

  String? steeredThreadId;
  String? steeredTurnId;
  String? steeredText;
  List<PendingAttachment>? steeredAttachments;
  int steerCallCount = 0;

  @override
  AgentCapabilities get capabilities => const AgentCapabilities(
    models: false,
    steerTurn: true,
    archiveThread: false,
    renameThread: false,
    interruptTurn: true,
  );

  @override
  Future<AgentThreadPage> listThreads({String? searchTerm}) async =>
      const AgentThreadPage(threads: <AgentThread>[activeThread]);

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async => const AgentSession(
    thread: activeThread,
    timeline: <TimelineEntry>[
      TimelineEntry(
        id: 'existing-active-message',
        kind: TimelineKind.agentMessage,
        text: 'Working',
        turnId: 'turn-running',
      ),
    ],
  );

  @override
  Future<void> steerTurn({
    required String threadId,
    required String turnId,
    required String text,
    List<PendingAttachment> attachments = const <PendingAttachment>[],
  }) async {
    steerCallCount += 1;
    steeredThreadId = threadId;
    steeredTurnId = turnId;
    steeredText = text;
    steeredAttachments = List<PendingAttachment>.of(attachments);
  }
}

class _FailingInterruptAgent extends _SteeringAgent {
  @override
  Future<void> interruptTurn({
    required String threadId,
    required String turnId,
  }) async {
    throw StateError('Agent 停止请求已失效');
  }
}

class _NoActiveInterruptAgent extends _SteeringAgent {
  @override
  Future<void> interruptTurn({
    required String threadId,
    required String turnId,
  }) async {
    throw const CodexRpcException(
      id: CodexRequestId.number(1),
      generation: 1,
      error: CodexRpcError(
        code: -32600,
        message: 'no active turn to interrupt',
      ),
    );
  }
}

class _StaleTimelineAgent extends _FailingTurnAgent {
  static const settledThread = AgentThread(
    id: 'settled-thread',
    title: 'Settled',
    cwd: '/workspace/project',
    status: 'idle',
  );
  static const staleTimeline = <TimelineEntry>[
    TimelineEntry(
      id: 'stale-in-progress',
      kind: TimelineKind.command,
      title: '运行命令',
      command: 'echo done',
      status: 'inProgress',
      turnId: 'turn-old',
    ),
  ];

  @override
  Future<AgentThreadPage> listThreads({String? searchTerm}) async =>
      const AgentThreadPage(threads: <AgentThread>[settledThread]);

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async =>
      const AgentSession(thread: settledThread, timeline: staleTimeline);
}

class _SubAgentNavigationAgent extends _FailingTurnAgent
    implements RemoteAgentThreadMetadataClient {
  _SubAgentNavigationAgent({this.agentKind = AgentKind.codex});

  static const rootThread = AgentThread(
    id: 'root-thread',
    title: 'Root thread',
    cwd: '/workspace/root',
    source: 'appServer',
  );
  static const childThread = AgentThread(
    id: 'child-thread',
    title: 'Child agent',
    cwd: '/workspace/root',
    source: 'subagent',
    createdAt: 100,
  );
  static const grandchildThread = AgentThread(
    id: 'grandchild-thread',
    title: 'Grandchild agent',
    cwd: '/workspace/root',
    source: 'subagent',
    createdAt: 200,
  );
  static const rootTimeline = <TimelineEntry>[
    TimelineEntry(
      id: 'root-message',
      kind: TimelineKind.agentMessage,
      text: 'Root response',
      turnId: 'root-turn',
    ),
    TimelineEntry(
      id: 'spawn-child',
      kind: TimelineKind.subAgent,
      subAgentActivity: 'spawnAgent',
      subAgentThreadId: 'child-thread',
      turnId: 'root-turn',
    ),
  ];
  static const childTimeline = <TimelineEntry>[
    TimelineEntry(
      id: 'child-message',
      kind: TimelineKind.agentMessage,
      text: 'Child response',
      turnId: 'child-turn',
    ),
    TimelineEntry(
      id: 'spawn-grandchild',
      kind: TimelineKind.subAgent,
      subAgentActivity: 'spawnAgent',
      subAgentThreadId: 'grandchild-thread',
      turnId: 'child-turn',
    ),
  ];
  static const grandchildTimeline = <TimelineEntry>[
    TimelineEntry(
      id: 'grandchild-message',
      kind: TimelineKind.agentMessage,
      text: 'Grandchild response',
      turnId: 'grandchild-turn',
    ),
  ];
  static const rootUsage = TokenUsage(
    last: TokenUsageBreakdown(totalTokens: 110),
    modelContextWindow: 1000,
  );
  static const childUsage = TokenUsage(
    last: TokenUsageBreakdown(totalTokens: 220),
    modelContextWindow: 2000,
  );
  static const grandchildUsage = TokenUsage(
    last: TokenUsageBreakdown(totalTokens: 330),
    modelContextWindow: 3000,
  );
  static const sessions = <String, AgentSession>{
    'root-thread': AgentSession(
      thread: rootThread,
      timeline: rootTimeline,
      tokenUsage: rootUsage,
    ),
    'child-thread': AgentSession(
      thread: childThread,
      timeline: childTimeline,
      tokenUsage: childUsage,
    ),
    'grandchild-thread': AgentSession(
      thread: grandchildThread,
      timeline: grandchildTimeline,
      tokenUsage: grandchildUsage,
    ),
  };

  final AgentKind agentKind;
  final Map<String, List<Completer<AgentSession>>> _resumeGates =
      <String, List<Completer<AgentSession>>>{};
  final List<String> resumedThreadIds = <String>[];
  final List<String> completedThreadIds = <String>[];

  @override
  AgentKind get kind => agentKind;

  @override
  AgentCapabilities get capabilities => switch (agentKind) {
    AgentKind.codex => AgentCapabilities.codex,
    AgentKind.openCode => AgentCapabilities.openCode,
    AgentKind.claudeCode => AgentCapabilities.claudeCode,
  };

  Completer<AgentSession> gateNextResume(String threadId) {
    final gate = Completer<AgentSession>();
    (_resumeGates[threadId] ??= <Completer<AgentSession>>[]).add(gate);
    return gate;
  }

  int resumeCount(String threadId) =>
      resumedThreadIds.where((id) => id == threadId).length;

  int completedResumeCount(String threadId) =>
      completedThreadIds.where((id) => id == threadId).length;

  @override
  Future<AgentThreadPage> listThreads({String? searchTerm}) async =>
      const AgentThreadPage(threads: <AgentThread>[rootThread]);

  @override
  Future<AgentThread> readThreadMetadata(String threadId) async =>
      sessions[threadId]?.thread ??
      (throw StateError('Unknown thread: $threadId'));

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    resumedThreadIds.add(threadId);
    try {
      final gates = _resumeGates[threadId];
      if (gates != null && gates.isNotEmpty) {
        return await gates.removeAt(0).future;
      }
      final session = sessions[threadId];
      if (session == null) throw StateError('Unknown thread: $threadId');
      return session;
    } finally {
      completedThreadIds.add(threadId);
    }
  }
}

class _LiveSubAgentNavigationAgent extends _SubAgentNavigationAgent {
  final StreamController<RemoteAgentEvent> eventController =
      StreamController<RemoteAgentEvent>.broadcast(sync: true);

  @override
  Stream<RemoteAgentEvent> get events => eventController.stream;

  void emitNotification(String method, Map<String, Object?> params) {
    eventController.add(
      RemoteAgentNotification(
        CodexRpcNotification(
          generation: 1,
          sequence: 1,
          raw: const {},
          method: method,
          params: params,
          isKnown: true,
        ),
      ),
    );
  }

  void emitChildActivity({
    String status = 'running',
    String parentTurn = 'parent-turn',
  }) {
    emitNotification('item/completed', {
      'threadId': 'root-thread',
      'turnId': parentTurn,
      'item': {
        'id': 'activity-$parentTurn',
        'type': 'collabAgentToolCall',
        'tool': 'wait',
        'status': 'completed',
        'receiverThreadIds': ['child-thread'],
        'agentsStates': {
          'child-thread': {'status': status},
        },
      },
    });
  }

  void emitChildTurn(String turnId, {String? completedStatus}) {
    emitNotification(
      completedStatus == null ? 'turn/started' : 'turn/completed',
      {
        'threadId': 'child-thread',
        'turn': {'id': turnId, 'status': ?completedStatus},
      },
    );
  }

  @override
  void close() {
    super.close();
    unawaited(eventController.close());
  }
}

class _SubAgentEventAgent extends _SubAgentNavigationAgent {
  static const _parentTurnId = 'parent-turn';
  static const _childThreadA = 'child-thread-a';
  static const _childThreadB = 'child-thread-b';

  final StreamController<RemoteAgentEvent> eventController =
      StreamController<RemoteAgentEvent>.broadcast(sync: true);

  @override
  Stream<RemoteAgentEvent> get events => eventController.stream;

  void emit(RemoteAgentEvent event) => eventController.add(event);

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    if (threadId == _SubAgentNavigationAgent.rootThread.id) {
      return AgentSession(
        thread: _SubAgentNavigationAgent.rootThread.copyWith(
          status: 'active',
          activeTurnId: _parentTurnId,
        ),
        timeline: const <TimelineEntry>[
          TimelineEntry(
            id: 'child-a-running',
            kind: TimelineKind.subAgent,
            status: 'running',
            turnId: _parentTurnId,
            subAgentActivity: 'spawnAgent',
            subAgentThreadId: _childThreadA,
          ),
          TimelineEntry(
            id: 'child-b-running',
            kind: TimelineKind.subAgent,
            status: 'running',
            turnId: _parentTurnId,
            subAgentActivity: 'spawnAgent',
            subAgentThreadId: _childThreadB,
          ),
        ],
      );
    }
    return super.resumeThread(threadId, approvalMode: approvalMode);
  }

  @override
  void close() {
    super.close();
    unawaited(eventController.close());
  }
}

class _PaginatedThreadAgent extends _SubAgentNavigationAgent
    implements RemoteAgentThreadPaginationClient {
  _PaginatedThreadAgent({
    this.firstPage = const AgentThreadPage(
      threads: <AgentThread>[_SubAgentNavigationAgent.rootThread],
      nextCursor: 'page-2',
    ),
    this.secondPage = const AgentThreadPage(
      threads: <AgentThread>[_SubAgentNavigationAgent.childThread],
    ),
  });

  final AgentThreadPage firstPage;
  final AgentThreadPage secondPage;

  @override
  Future<AgentThreadPage> listThreads({String? searchTerm}) async => firstPage;

  @override
  Future<AgentThreadPage> listThreadsPage({
    String? searchTerm,
    String? cursor,
  }) async {
    if (cursor != 'page-2') throw StateError('分页游标错误');
    return secondPage;
  }
}

class _HistoryEditHost extends _FingerprintClient
    implements RemoteServerAttachmentCheckClient {
  final checks = <List<String>>[];
  bool missing = false;

  @override
  Future<void> checkRemoteAttachments(List<String> paths) async {
    checks.add(paths);
    if (missing) throw StateError('无法读取原附件');
  }
}

class _HistoryEditAgent extends _LiveSubAgentNavigationAgent
    implements
        RemoteAgentThreadRevertClient,
        RemoteAgentThreadInspectionClient {
  static const first = TimelineEntry(
    id: 'user-1',
    turnId: 'turn-1',
    turnStatus: 'completed',
    kind: TimelineKind.userMessage,
    text: '开头',
  );
  static const target = TimelineEntry(
    id: 'user-2',
    turnId: 'turn-2',
    turnStatus: 'completed',
    kind: TimelineKind.userMessage,
    text: '继续',
  );
  static const image = MessageAttachment(
    name: 'photo.png',
    remotePath: '/uploads/photo.png',
    mimeType: 'image/*',
  );
  static const root = _SubAgentNavigationAgent.rootThread;

  _HistoryEditAgent({TimelineEntry message = target, bool includeSteer = false})
    : history = [
        first,
        const TimelineEntry(
          id: 'answer-1',
          turnId: 'turn-1',
          turnStatus: 'completed',
          kind: TimelineKind.agentMessage,
          text: '保留回复',
        ),
        message,
        if (includeSteer) message.copyWith(id: 'steer', text: '中途引导'),
        const TimelineEntry(
          id: 'tool-2',
          turnId: 'turn-2',
          turnStatus: 'completed',
          kind: TimelineKind.command,
          command: 'pwd',
        ),
        const TimelineEntry(
          id: 'answer-2',
          turnId: 'turn-2',
          turnStatus: 'completed',
          kind: TimelineKind.agentMessage,
          text: '旧回复',
        ),
        target.copyWith(id: 'user-3', turnId: 'turn-3'),
        const TimelineEntry(
          id: 'answer-3',
          turnId: 'turn-3',
          turnStatus: 'completed',
          kind: TimelineKind.agentMessage,
          text: '后续回复',
        ),
      ];

  List<TimelineEntry> history;
  final calls = <String>[];
  Completer<void>? verifyGate;
  Completer<void>? revertGate;
  TimelineEntry? remoteFirst;
  String? editCursor;
  AgentSession? refreshedPage;
  bool rejectRevert = false;
  bool failSend = false;

  @override
  bool supportsRevertAtTurn = true;

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) => threadId == root.id
      ? readThread(threadId)
      : super.resumeThread(threadId, approvalMode: approvalMode);

  @override
  Future<AgentSession> readThread(String threadId) async {
    if (threadId != root.id) {
      return _SubAgentNavigationAgent.sessions[threadId]!;
    }
    return refreshedPage ??
        AgentSession(
          thread: root,
          timeline: history,
          nextTurnsCursor: editCursor,
        );
  }

  @override
  Future<TimelineEntry> firstUserMessageAtTurn({
    required String threadId,
    required String turnId,
  }) async {
    calls.add('verify:$threadId:$turnId');
    await verifyGate?.future;
    return remoteFirst ??
        history.firstWhere(
          (row) => row.turnId == turnId && row.kind == TimelineKind.userMessage,
        );
  }

  @override
  Future<AgentThread> revertAtTurn({
    required String threadId,
    required String turnId,
  }) async {
    calls.add('revert:$threadId:$turnId');
    await revertGate?.future;
    if (rejectRevert) throw StateError('服务器拒绝回退');
    history = history.takeWhile((row) => row.turnId != turnId).toList();
    emitNotification('thread/reverted', {'threadId': threadId});
    return root;
  }

  @override
  Future<String> startTurn({
    required String threadId,
    required String text,
    List<PendingAttachment> attachments = const [],
    String? model,
    String? effort,
    String? subagentModel,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
    String? cwd,
  }) async {
    calls.add('start:$threadId');
    startedText = text;
    startedAttachments = attachments;
    if (failSend) throw StateError('模型暂时不可用');
    return 'edited-turn';
  }
}

class _ForkAgent extends _ThreadMutationAgent
    implements RemoteAgentThreadForkClient, RemoteAgentThreadPaginationClient {
  _ForkAgent({
    this.sourceTitle = 'Root thread',
    this.firstMatches = const AgentThreadPage(threads: []),
    this.nextMatches = const AgentThreadPage(threads: []),
    this.failRename = false,
  });
  final String sourceTitle;
  final AgentThreadPage firstMatches;
  final AgentThreadPage nextMatches;
  final bool failRename;
  final searchPages = <(String?, String?)>[];
  final renames = <(String, String)>[];
  String? storedName;
  Completer<AgentThreadPage>? pageGate;
  static const fork = AgentThread(id: 'independent-fork', title: '分支');
  static const anchor = TimelineEntry(
    id: 'answer',
    kind: TimelineKind.agentMessage,
    turnId: 'stable-turn',
    turnStatus: 'completed',
  );
  static const later = TimelineEntry(
    id: 'later',
    kind: TimelineKind.agentMessage,
    turnId: 'subsequent-turn',
    turnStatus: 'completed',
  );
  final requests = <(String, String)>[];
  final result = Completer<AgentThread>();
  @override
  bool supportsForkAtTurn = true;

  @override
  Future<AgentThreadPage> listThreads({String? searchTerm}) async {
    if (searchTerm?.isNotEmpty != true) {
      return super.listThreads(searchTerm: searchTerm);
    }
    searchPages.add((searchTerm, null));
    return pageGate?.future ?? Future.value(firstMatches);
  }

  @override
  Future<AgentThreadPage> listThreadsPage({
    String? searchTerm,
    String? cursor,
  }) async {
    searchPages.add((searchTerm, cursor));
    return nextMatches;
  }

  @override
  Future<void> setThreadName(String threadId, String name) async {
    renames.add((threadId, name));
    if (failRename) throw StateError('rename failed');
    storedName = name;
  }

  @override
  Future<AgentThread> forkAtTurn({
    required String threadId,
    required String turnId,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
  }) async {
    requests.add((threadId, turnId));
    return result.future;
  }

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    if (threadId == fork.id) {
      return AgentSession(
        thread: fork.copyWith(title: storedName ?? fork.title),
        timeline: const [anchor],
      );
    }
    if (threadId == _SubAgentNavigationAgent.rootThread.id) {
      return AgentSession(
        thread: _SubAgentNavigationAgent.rootThread.copyWith(
          title: sourceTitle,
        ),
        timeline: [
          anchor,
          for (final status in ['', 'failed', 'inProgress', 'interrupted'])
            anchor.copyWith(
              id: 'settled-tool-$status',
              status: 'completed',
              turnId: 'turn-$status',
              turnStatus: status,
            ),
          later,
          anchor.copyWith(id: 'mixed-completed', turnId: 'mixed'),
          anchor.copyWith(
            id: 'mixed-failed',
            turnId: 'mixed',
            turnStatus: 'failed',
          ),
        ],
      );
    }
    return super.resumeThread(threadId, approvalMode: approvalMode);
  }
}

class _ThreadMutationAgent extends _SubAgentNavigationAgent
    implements RemoteAgentThreadMutationClient {
  String? compactedThreadId;

  @override
  Future<void> compactThread(String threadId) async {
    compactedThreadId = threadId;
  }

  @override
  Future<AgentSession> rollbackThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    int turns = 1,
  }) async => _SubAgentNavigationAgent.sessions[threadId]!;

  @override
  Future<void> archiveThread(String threadId) async {}

  @override
  Future<void> setThreadName(String threadId, String name) async {}

  @override
  Future<void> startReview(String threadId) async {}

  @override
  Future<ThreadGoal?> getThreadGoal(String threadId) async => null;

  @override
  Future<ThreadGoal> setThreadGoal(
    String threadId, {
    String? objective,
    ThreadGoalStatus? status,
    int? tokenBudget,
  }) async => ThreadGoal(
    threadId: threadId,
    objective: objective ?? '',
    status: status ?? ThreadGoalStatus.unknown,
    tokenBudget: tokenBudget,
  );

  @override
  Future<void> clearThreadGoal(String threadId) async {}
}

class _CopyDetailAgent extends _SubAgentNavigationAgent
    implements RemoteAgentHistoryDetailsClient {
  _CopyDetailAgent(this.timeline);
  final List<TimelineEntry> timeline;
  final detailRequests = <(String, String, String)>[];
  final pending = <Completer<AgentHistoryDetails>>[];

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    if (threadId != _SubAgentNavigationAgent.rootThread.id) {
      return super.resumeThread(threadId, approvalMode: approvalMode);
    }
    return AgentSession(
      thread: _SubAgentNavigationAgent.rootThread,
      timeline: timeline,
    );
  }

  @override
  Future<AgentHistoryDetails> readHistoryItem({
    required String threadId,
    required String turnId,
    required String itemId,
  }) {
    detailRequests.add((threadId, turnId, itemId));
    final gate = Completer<AgentHistoryDetails>();
    pending.add(gate);
    return gate.future;
  }
}

class _ConnectFailingAgent extends _FailingTurnAgent {
  @override
  Future<void> connect(ServerProfile profile, RemoteServerClient host) async {
    throw StateError('Agent 启动失败');
  }
}

class _RequiresValidWorkspaceAgent extends _FailingTurnAgent {
  @override
  Future<void> connect(ServerProfile profile, RemoteServerClient host) async {
    if (profile.workspace != '/users/fixture') throw StateError('目录不存在');
    await super.connect(profile, host);
  }
}

class _BlockingThreadListAgent extends _FailingTurnAgent {
  final Completer<AgentThreadPage> firstThreadList =
      Completer<AgentThreadPage>();
  int threadListCalls = 0;

  @override
  Future<AgentThreadPage> listThreads({String? searchTerm}) {
    threadListCalls++;
    if (threadListCalls == 1) return firstThreadList.future;
    return super.listThreads(searchTerm: searchTerm);
  }
}

class _HostBoundDisconnectAgent extends _FailingTurnAgent {
  RemoteServerClient? connectedHost;
  bool hostWasConnectedWhenDisconnectStarted = false;

  @override
  Future<void> connect(ServerProfile profile, RemoteServerClient host) async {
    connectedHost = host;
    await super.connect(profile, host);
  }

  @override
  Future<void> disconnect() async {
    hostWasConnectedWhenDisconnectStarted = connectedHost?.isConnected ?? false;
    connected = false;
    await connectedHost?.done;
  }
}

class _SettingsAgent extends _FailingTurnAgent
    implements RemoteAgentGlobalSettingsClient, RemoteAgentApiModelClient {
  List<AgentThread> listedThreads = const <AgentThread>[
    _FailingTurnAgent.thread,
  ];
  AgentGlobalSettings readValue = const AgentGlobalSettings(
    baseUrl: 'https://models.example/v1',
    model: 'gpt-test',
    reasoningEffort: 'high',
    modelProvider: 'custom-provider',
    hasStoredAuthentication: true,
    apiKey: 'sk-server-value',
    proxyUrl: 'http://127.0.0.1:7890',
  );
  Completer<AgentGlobalSettings>? readCompleter;
  AgentConnectionTestResult testValue = const AgentConnectionTestResult(
    successful: true,
    message: '模型可用',
  );
  int readCalls = 0;
  int testCalls = 0;
  int writeCalls = 0;
  int fetchApiModelsCalls = 0;
  int? failConnectAttempt;
  List<AgentModel> modelList = const <AgentModel>[];
  List<ApiModelOption> apiModelList = const <ApiModelOption>[
    ApiModelOption(modelId: 'gpt-api-model'),
  ];
  String? testedBaseUrl;
  String? testedApiKey;
  String? testedProxyUrl;
  String? testedModel;
  String? writtenBaseUrl;
  String? writtenApiKey;
  String? writtenProxyUrl;
  String? writtenDefaultModel;
  String? writtenDefaultSubagentModel;
  String? writtenDefaultEffort;
  bool? writtenPreserveProvider;
  String? fetchedBaseUrl;
  String? fetchedApiKey;
  String? fetchedProxyUrl;

  @override
  AgentCapabilities get capabilities => AgentCapabilities.codex;

  @override
  Future<void> connect(ServerProfile profile, RemoteServerClient host) async {
    if (connectCount + 1 == failConnectAttempt) {
      connectCount++;
      connected = false;
      throw StateError('settings restart rejected');
    }
    await super.connect(profile, host);
  }

  @override
  Future<List<AgentModel>> listModels() async => modelList;

  @override
  Future<AgentThreadPage> listThreads({String? searchTerm}) async =>
      AgentThreadPage(threads: listedThreads);

  @override
  Future<AgentGlobalSettings> readGlobalSettings(ServerProfile profile) {
    readCalls++;
    return readCompleter?.future ?? Future.value(readValue);
  }

  @override
  Future<AgentConnectionTestResult> testGlobalSettings(
    ServerProfile profile, {
    required String baseUrl,
    required String apiKey,
    required String proxyUrl,
    required String testModel,
  }) async {
    testCalls++;
    testedBaseUrl = baseUrl;
    testedApiKey = apiKey;
    testedProxyUrl = proxyUrl;
    testedModel = testModel;
    return testValue;
  }

  @override
  Future<void> writeGlobalSettings(
    ServerProfile profile, {
    required String baseUrl,
    required String apiKey,
    required String proxyUrl,
    required String defaultModel,
    String defaultSubagentModel = '',
    required String defaultReasoningEffort,
    String? websocketPolicy,
    required bool preserveCurrentProvider,
    int contextLimit = 0,
  }) async {
    writeCalls++;
    writtenDefaultSubagentModel = defaultSubagentModel;
    writtenBaseUrl = baseUrl;
    writtenApiKey = apiKey;
    writtenProxyUrl = proxyUrl;
    writtenDefaultModel = defaultModel;
    writtenDefaultEffort = defaultReasoningEffort;
    writtenPreserveProvider = preserveCurrentProvider;
  }

  @override
  Future<List<ApiModelOption>> fetchApiModels(
    ServerProfile profile, {
    required String baseUrl,
    required String apiKey,
    required String proxyUrl,
  }) async {
    fetchApiModelsCalls++;
    fetchedBaseUrl = baseUrl;
    fetchedApiKey = apiKey;
    fetchedProxyUrl = proxyUrl;
    return apiModelList;
  }
}

class _ClaudeSettingsAgent extends _SettingsAgent {
  @override
  AgentKind get kind => AgentKind.claudeCode;

  @override
  AgentCapabilities get capabilities => AgentCapabilities.claudeCode;
}

class _RuntimeAgent extends _FailingTurnAgent
    implements RemoteAgentRuntimeClient {
  _RuntimeAgent({this.runtimeKind = AgentKind.codex});

  final AgentKind runtimeKind;

  @override
  AgentKind get kind => runtimeKind;

  String selectedVersion(ServerProfile profile) => switch (runtimeKind) {
    AgentKind.codex => profile.codexVersion,
    AgentKind.openCode => profile.openCodeVersion,
    AgentKind.claudeCode => profile.claudeCodeVersion,
  };

  bool installed = false;
  bool failNextInstall = false;
  Completer<void>? inspectGate;
  Completer<void>? installGate;
  int inspectCalls = 0;
  final List<String> inspectedVersions = [];
  String? initialClaudeVersion;
  int installCalls = 0;
  String? installedProxy;
  String? installedVersion;
  String? connectedRemoteCommand;

  @override
  Future<void> connect(ServerProfile profile, RemoteServerClient host) async {
    connectedRemoteCommand = profile.remoteCommand;
    await super.connect(profile, host);
  }

  @override
  Future<AgentRuntimeInspection> inspectRuntime(
    ServerProfile profile,
    RemoteServerClient host,
  ) async {
    inspectCalls++;
    inspectedVersions.add(selectedVersion(profile));
    final gate = inspectGate;
    inspectGate = null;
    await gate?.future;
    if (runtimeKind == AgentKind.claudeCode) {
      const bridge = 'fixture bridge';
      final detected = installed ? installedVersion : initialClaudeVersion;
      // Use the production probe decoder: a mock that always marks a missing
      // CLI installable would hide a regression in the tab-to-prompt path.
      return ClaudeCodeBootstrap.inspect(
        [
          '__CODEX_REMOTE_OS=Linux',
          '__CODEX_REMOTE_ARCH=x86_64',
          '__CODEX_REMOTE_HOME=/root',
          '__CODEX_REMOTE_LIBC=glibc',
          '__CODEX_REMOTE_HAS_SHELL=1',
          '__CODEX_REMOTE_HAS_TAR=1',
          '__CODEX_REMOTE_HAS_SHA256=1',
          '__CODEX_REMOTE_HAS_FLOCK=1',
          '__CODEX_REMOTE_HAS_SETSID_WAIT=1',
          '__CODEX_REMOTE_DOWNLOADER=curl',
          '__CODEX_REMOTE_CLAUDE_HAS_BASH=1',
          '__CODEX_REMOTE_CLAUDE_NODE=/usr/bin/node',
          if (detected != null) ...[
            '__CODEX_REMOTE_CLAUDE_PATH=/root/.local/bin/claude',
            '__CODEX_REMOTE_CLAUDE_VERSION=$detected (Claude Code)',
          ],
          if (installed) ...[
            '__CODEX_REMOTE_CLAUDE_BRIDGE=/root/.local/bin/codex-remote-claude-bridge',
            '__CODEX_REMOTE_CLAUDE_BRIDGE_SHA256=${ClaudeCodeBootstrap.bridgeSha256(bridge)}',
            '__CODEX_REMOTE_CLAUDE_LAUNCHER_SHA256=${ClaudeCodeBootstrap.bridgeSha256(ClaudeCodeBootstrap.launcherSource)}',
          ],
        ].join('\n'),
        bridgeSource: bridge,
        claudeVersion: selectedVersion(profile),
      );
    }
    return AgentRuntimeInspection(
      os: 'Linux',
      architecture: 'x86_64',
      home: '/root',
      libc: 'glibc',
      managedVersion: installed ? 'codex-cli $installedVersion' : null,
      managedPath: installed ? '/root/.local/bin/codex-remote' : null,
      hasShell: true,
      hasTar: true,
      hasSha256: true,
      hasFlock: true,
      hasSetsidWait: true,
      downloader: 'curl',
      expectedVersion: selectedVersion(profile),
    );
  }

  @override
  Future<void> installRuntime(
    ServerProfile profile,
    RemoteServerClient host, {
    required void Function(RemoteInstallProgress progress) onProgress,
  }) async {
    installCalls++;
    installedProxy = profile.proxyUrl;
    onProgress(
      const RemoteInstallProgress(
        percent: 38,
        message: '下载独立 Node.js 运行时',
        detail: '12 MB / 32 MB',
        downloadPercent: 37,
      ),
    );
    await installGate?.future;
    if (failNextInstall) {
      failNextInstall = false;
      throw StateError('模拟下载失败');
    }
    installed = true;
    installedVersion = selectedVersion(profile);
    onProgress(
      const RemoteInstallProgress(
        percent: 100,
        message: '安装完成',
        detail: 'Codex app-server 已就绪',
      ),
    );
  }

  @override
  Future<void> uninstallRuntime(
    ServerProfile profile,
    RemoteServerClient host,
  ) async {
    installed = false;
  }
}

class _VersionHost extends _ReconnectableHost
    implements RemoteServerScriptClient {
  final requests = <({String script, Completer<String> response})>[];

  @override
  Future<String> runShellScript(
    String script, {
    Duration timeout = const Duration(seconds: 15),
    int maxOutputBytes = 1024 * 1024,
  }) {
    final response = Completer<String>();
    requests.add((script: script, response: response));
    return response.future;
  }
}

class _ControlledCodexCatalog extends CodexVersionCatalog {
  final response = Completer<List<String>>();
  int calls = 0;

  @override
  Future<List<String>> fetch() {
    calls++;
    return response.future;
  }
}

class _ControlledOpenCodeCatalog extends OpenCodeVersionCatalog {
  Completer<List<String>> response = Completer<List<String>>();

  @override
  Future<List<String>> fetch() => response.future;
}

class _ControlledClaudeCodeCatalog extends ClaudeCodeVersionCatalog {
  final response = Completer<List<String>>();

  @override
  Future<List<String>> fetch() => response.future;
}

class _ApprovalAgent extends _SubAgentNavigationAgent
    implements RemoteAgentApprovalClient {
  final StreamController<RemoteAgentEvent> _eventController =
      StreamController<RemoteAgentEvent>.broadcast(sync: true);
  final List<ApprovalPrompt> answeredPrompts = <ApprovalPrompt>[];
  Completer<void>? answerStarted;
  Completer<void>? answerGate;

  @override
  AgentCapabilities get capabilities => AgentCapabilities.codex;

  @override
  Stream<RemoteAgentEvent> get events => _eventController.stream;

  void emitApproval({
    required String requestId,
    required String threadId,
    String reason = '需要执行命令',
  }) {
    _eventController.add(
      RemoteAgentServerRequest(
        CodexServerRequest(
          generation: 1,
          raw: const <String, Object?>{},
          id: CodexRequestId.string(requestId),
          method: 'item/commandExecution/requestApproval',
          params: <String, Object?>{
            'threadId': threadId,
            'turnId': 'turn-$threadId',
            'itemId': 'item-$requestId',
            'reason': reason,
            'command': 'echo approval',
            'cwd': '/workspace',
          },
        ),
      ),
    );
  }

  @override
  Future<void> answerApproval(
    ApprovalPrompt prompt, {
    required bool accept,
    Map<String, String> answers = const <String, String>{},
  }) async {
    answeredPrompts.add(prompt);
    final started = answerStarted;
    if (started != null && !started.isCompleted) started.complete();
    await answerGate?.future;
  }

  @override
  void close() {
    super.close();
    unawaited(_eventController.close());
  }
}

const _firstProfile = ServerProfile(
  id: 'first',
  name: 'First',
  host: 'first.example',
  username: 'root',
  authMode: AuthMode.password,
  password: 'secret',
  hostFingerprint: 'SHA256:first',
);

const _secondProfile = ServerProfile(
  id: 'second',
  name: 'Second',
  host: 'second.example',
  username: 'root',
  authMode: AuthMode.password,
  password: 'secret',
  hostFingerprint: 'SHA256:second',
);

const _localLinuxInstance = LocalLinuxInstance(
  port: 41234,
  password: 'generated-password',
  architecture: 'arm64-v8a',
  rootfsVersion: 'debian-test',
);

class _SubAgentHarness {
  const _SubAgentHarness({
    required this.store,
    required this.connections,
    required this.agents,
    required this.controller,
    required this.agent,
    required this.profile,
  });

  final _MemoryProfileStore store;
  final ServerConnectionManager connections;
  final AgentConnectionManager agents;
  final AppController controller;
  final _SubAgentNavigationAgent agent;
  final ServerProfile profile;
}

Future<_SubAgentHarness> _createSubAgentHarness({
  StoredProfiles? storedProfiles,
  _SubAgentNavigationAgent? agent,
  RemoteAgentClientFactory? clientFactory,
  _FingerprintClient? host,
}) async {
  final primaryAgent = agent ?? _SubAgentNavigationAgent();
  final initial =
      storedProfiles ??
      StoredProfiles(
        profiles: [_firstProfile.copyWith(workspacePromptShown: true)],
        selectedProfileId: _firstProfile.id,
      );
  final profile = initial.profiles.firstWhere(
    (candidate) => candidate.id == _firstProfile.id,
  );
  final store = _MemoryProfileStore(initial);
  final selectedHost = host ?? _FingerprintClient();
  final connections = ServerConnectionManager(
    clientFactory: () => selectedHost,
  );
  final agents = AgentConnectionManager(
    connections,
    clientFactory: clientFactory ?? (kind) => primaryAgent,
  );
  final controller = AppController(store, connections, agents);
  addTearDown(() async {
    controller.dispose();
    await agents.close();
    await connections.close();
  });

  await _waitUntilInitialized(controller);
  await controller.requestConnect(profile);
  await controller.ensureActiveAgent();
  await _waitUntil(
    () =>
        controller.state.activeAgentCapabilities.subAgents &&
        controller.state.threads.any(
          (thread) => thread.id == _SubAgentNavigationAgent.rootThread.id,
        ),
  );
  controller.openThread(_SubAgentNavigationAgent.rootThread);
  await _waitUntil(
    () =>
        controller.state.activeThread?.id ==
            _SubAgentNavigationAgent.rootThread.id &&
        !controller.state.loading,
  );
  return _SubAgentHarness(
    store: store,
    connections: connections,
    agents: agents,
    controller: controller,
    agent: primaryAgent,
    profile: profile,
  );
}

Future<void> _openSubAgent(
  _SubAgentHarness harness,
  AgentThread thread,
  String name,
) async {
  harness.controller.openSubAgentThread(thread.id, name);
  await _waitUntil(
    () =>
        harness.controller.state.activeThread?.id == thread.id &&
        !harness.controller.state.loading,
  );
}

class _DeepLinkInspectionAgent extends _SubAgentNavigationAgent
    implements RemoteAgentThreadInspectionClient {
  final readIds = <String>[];

  @override
  Future<AgentSession> readThread(String id) async {
    readIds.add(id);
    return _SubAgentNavigationAgent.sessions[id] ?? (throw StateError('会话不存在'));
  }
}

class _GatedTakeoverHost extends _FingerprintClient
    implements RemoteServerScriptClient {
  final started = Completer<void>();
  final result = Completer<String>();

  @override
  Future<String> runShellScript(
    String script, {
    Duration timeout = const Duration(seconds: 15),
    int maxOutputBytes = 1024 * 1024,
  }) {
    started.complete();
    return result.future;
  }
}

class _ExternallyOwnedNavigationAgent extends _SubAgentNavigationAgent {
  static final ownedThread = _SubAgentNavigationAgent.rootThread.copyWith(
    isExternallyOwned: true,
  );

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    resumedThreadIds.add(threadId);
    return AgentSession(
      thread: ownedThread,
      timeline: _SubAgentNavigationAgent.rootTimeline,
    );
  }
}

void main() {
  test(
    'completion notification does not open on a newly selected server',
    () async {
      final profiles = [
        _firstProfile.copyWith(workspacePromptShown: true),
        _secondProfile.copyWith(workspacePromptShown: true),
      ];
      final store = _GatedAgentSelectionStore(
        StoredProfiles(profiles: profiles, selectedProfileId: _firstProfile.id),
      );
      final connections = ServerConnectionManager(
        profiledClientFactory: (_) => _FingerprintClient(),
      );
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => _SubAgentNavigationAgent(agentKind: kind),
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(profiles.first);
      await controller.ensureActiveAgent();
      controller.selectAgent(AgentKind.openCode);
      await _waitUntil(
        () => controller.state.activeAgent == AgentKind.openCode,
      );
      await controller.ensureActiveAgent();
      await controller.requestConnect(profiles.last);
      await controller.ensureActiveAgent();
      controller.selectProfile(_firstProfile.id);
      await _waitUntil(
        () =>
            controller.state.selectedProfileId == _firstProfile.id &&
            controller.state.activeAgent == AgentKind.openCode,
      );
      await pumpEventQueue();

      store.armed = true;
      final pending = controller.openCompletedThread(
        _firstProfile.id,
        AgentKind.codex,
        _SubAgentNavigationAgent.rootThread.id,
      );
      await store.started.future;
      controller.selectProfile(_secondProfile.id);
      await _waitUntil(
        () => controller.state.selectedProfileId == _secondProfile.id,
      );
      store.release.complete();
      await pending;
      await pumpEventQueue();

      expect(controller.state.selectedProfileId, _secondProfile.id);
      expect(controller.state.screen, AppScreen.threads);
      expect(controller.state.activeThread, isNull);
      expect(controller.state.error, isNull);
    },
  );

  test(
    'completed takeover does not reopen a conversation after leaving',
    () async {
      final host = _GatedTakeoverHost();
      final agent = _ExternallyOwnedNavigationAgent();
      final h = await _createSubAgentHarness(agent: agent, host: host);
      expect(h.controller.state.activeThread?.isExternallyOwned, isTrue);
      final originalResumes = agent.resumedThreadIds.length;

      final pending = h.controller.forceTakeoverActiveThread();
      await host.started.future;
      h.controller.backToThreadList();
      host.result.complete('CODEX_TAKEOVER|terminated|1');
      await pending;
      await pumpEventQueue();

      expect(h.controller.state.screen, AppScreen.threads);
      expect(h.controller.state.activeThread, isNull);
      expect(h.controller.state.loading, isFalse);
      expect(agent.resumedThreadIds.length, originalResumes);
    },
  );

  for (final fails in [false, true]) {
    test(
      'late SSH completion does not change another server (failure=$fails)',
      () async {
        final slow = _GatedConnectHost();
        final other = _FingerprintClient();
        final store = _MemoryProfileStore(
          const StoredProfiles(profiles: [_firstProfile, _secondProfile]),
        );
        final connections = ServerConnectionManager(
          profiledClientFactory: (p) => p.id == _firstProfile.id ? slow : other,
        );
        final controller = AppController(store, connections);
        addTearDown(() async {
          controller.dispose();
          await connections.close();
        });
        final pending = controller.requestConnect(_firstProfile);
        await slow.started.future;
        controller.selectProfile(_secondProfile.id);
        await _waitUntil(
          () => controller.state.selectedProfileId == _secondProfile.id,
        );
        if (fails) {
          slow.release.completeError(StateError('first connection failed'));
        } else {
          slow.release.complete();
        }
        await pending;
        expect(controller.state.selectedProfileId, _secondProfile.id);
        expect(controller.state.screen, AppScreen.servers);
        expect(controller.state.error, isNull);
        expect(controller.state.loading, isFalse);
        expect(
          connections.states[_firstProfile.id]?.phase,
          fails ? ConnectionPhase.failed : ConnectionPhase.connected,
        );
        expect(
          controller.backgroundConnectionIntent.hostProfileIds.contains(
            _firstProfile.id,
          ),
          !fails,
        );
      },
    );
  }
  group('conversation deep link', () {
    test(
      'old child outside first page is inspected and never resumed as writer',
      () async {
        final agent = _DeepLinkInspectionAgent();
        final h = await _createSubAgentHarness(agent: agent);
        await h.controller.openConversationDeepLink(
          ConversationDeepLink(
            profileId: h.profile.id,
            agent: AgentKind.codex,
            threadId: 'child-thread',
          ),
          confirmConnection: (_) async => fail('already connected'),
        );
        await _waitUntil(
          () =>
              h.controller.state.screen == AppScreen.agentWork &&
              !h.controller.state.loading,
        );
        expect(h.controller.state.activeThread?.id, 'child-thread');
        expect(h.controller.state.isThreadReadOnly, isTrue);
        expect(agent.readIds, contains('child-thread'));
        expect(agent.resumedThreadIds, isNot(contains('child-thread')));
      },
    );

    test('unknown profile does not navigate or attempt connection', () async {
      final h = await _createSubAgentHarness();
      await h.controller.openConversationDeepLink(
        const ConversationDeepLink(
          profileId: 'not-local',
          agent: AgentKind.codex,
          threadId: 'root-thread',
        ),
        confirmConnection: (_) async => fail('unknown profile'),
      );
      expect(h.controller.state.activeThread?.id, 'root-thread');
      expect(h.controller.state.error, contains('没有'));
    });

    test(
      'cold disconnected bookmark requires consent before normal saved-profile connect',
      () async {
        final profile = _firstProfile.copyWith(workspacePromptShown: true);
        final store = _MemoryProfileStore(StoredProfiles(profiles: [profile]));
        final host = _FingerprintClient();
        final connections = ServerConnectionManager(clientFactory: () => host);
        final agents = AgentConnectionManager(
          connections,
          clientFactory: (_) => _DeepLinkInspectionAgent(),
        );
        final controller = AppController(store, connections, agents);
        addTearDown(() async {
          controller.dispose();
          await agents.close();
          await connections.close();
        });
        final link = ConversationDeepLink(
          profileId: profile.id,
          agent: AgentKind.codex,
          threadId: 'root-thread',
        );
        await controller.openConversationDeepLink(
          link,
          confirmConnection: (_) async => false,
        );
        expect(host.connected, isFalse);
        await controller.openConversationDeepLink(
          link,
          confirmConnection: (selected) async => selected.id == profile.id,
        );
        await _waitUntil(
          () =>
              controller.state.activeThread?.id == 'root-thread' &&
              !controller.state.loading,
        );
        expect(host.connected, isTrue);
      },
    );
  });
  group('copy final reply', () {
    const finalRow = TimelineEntry(
      id: 'final',
      kind: TimelineKind.agentMessage,
      turnId: 'turn',
      turnStatus: 'completed',
      agentMessagePhase: 'final_answer',
      text: '  ## Heading\n\n    firstLine();\n    secondLine();  \n',
    );
    final preview = finalRow.copyWith(
      id: 'visible-preview',
      text: 'This is only the visible preview',
      detailsItemId: 'full-reply-id',
    );
    test(
      'selects final by turn and copies exact Markdown, never trailing tools or another answer',
      () async {
        final legacy = finalRow.copyWith(
          id: 'legacy',
          turnId: 'legacy-turn',
          agentMessagePhase: '',
          text: '  legacy\n',
        );
        final agent = _CopyDetailAgent([
          finalRow.copyWith(
            id: 'started',
            agentMessagePhase: 'commentary',
            text: 'status',
          ),
          finalRow,
          finalRow.copyWith(id: 'tool', kind: TimelineKind.tool, text: 'tool'),
          finalRow.copyWith(
            id: 'notice',
            kind: TimelineKind.notice,
            text: 'notice',
          ),
          legacy,
          legacy.copyWith(
            id: 'last-tool',
            kind: TimelineKind.command,
            text: 'after legacy',
          ),
          finalRow.copyWith(
            id: 'other',
            turnId: 'other-turn',
            text: 'other answer',
          ),
        ]);
        final harness = await _createSubAgentHarness(agent: agent);
        final controller = harness.controller;
        expect(controller.finalReplyForTurn('turn'), finalRow);
        expect(await controller.textForCopyAtTurn('turn'), finalRow.text);
        expect(await controller.textForCopyAtTurn('legacy-turn'), '  legacy\n');
        expect(
          await controller.textForCopyAtTurn('other-turn'),
          'other answer',
        );
        expect(controller.finalReplyForTurn('unknown-turn'), isNull);
        expect(agent.detailRequests, isEmpty);
      },
    );

    test(
      'does not fall back to earlier messages for restricted, absent or nonfinal answers',
      () async {
        final restricted = CodexPayloadParser.parseItem({
          'id': 'unavailable',
          'type': 'agentMessage',
          'text': 'hidden',
          'moderation': {
            'display': {'version': 1, 'mode': 'hide'},
          },
        }, turnId: 'restricted-legacy')!.copyWith(turnStatus: 'completed');
        final rows = [
          for (final phase in [
            'commentary',
            'partial_answer',
            'unknown',
            'restricted-legacy',
            'restricted-final',
          ]) ...[
            finalRow.copyWith(
              id: 'prior-$phase',
              turnId: phase,
              agentMessagePhase: '',
              text: 'not a fallback',
            ),
            if (phase.startsWith('restricted'))
              restricted.copyWith(
                turnId: phase,
                agentMessagePhase: phase == 'restricted-final'
                    ? 'final_answer'
                    : '',
              )
            else
              finalRow.copyWith(
                id: 'nonfinal-$phase',
                turnId: phase,
                agentMessagePhase: phase,
              ),
          ],
          finalRow.copyWith(
            id: 'only-command',
            turnId: 'tool-only',
            kind: TimelineKind.command,
          ),
          finalRow.copyWith(
            id: 'failed',
            turnId: 'not-completed',
            turnStatus: 'failed',
          ),
        ];
        final agent = _CopyDetailAgent(rows);
        final controller = (await _createSubAgentHarness(
          agent: agent,
        )).controller;
        for (final id in rows.map((r) => r.turnId).toSet()) {
          expect(controller.finalReplyForTurn(id), isNull, reason: id);
          expect(await controller.textForCopyAtTurn(id), isNull, reason: id);
        }
        expect(agent.detailRequests, isEmpty);
      },
    );

    test(
      'reads only exact native lazy detail, never copies or expands the preview',
      () async {
        final agent = _CopyDetailAgent([preview]);
        final controller = (await _createSubAgentHarness(
          agent: agent,
        )).controller;
        final full = finalRow.copyWith(id: preview.detailsItemId);
        Future<String?> read(List<TimelineEntry> response) async {
          final pending = controller.textForCopyAtTurn('turn');
          await _waitUntil(() => agent.pending.isNotEmpty);
          expect(agent.detailRequests.last, (
            _SubAgentNavigationAgent.rootThread.id,
            'turn',
            'full-reply-id',
          ));
          agent.pending.removeAt(0).complete(AgentHistoryDetails(response));
          return pending;
        }

        expect(await read([full]), finalRow.text);
        for (final invalid in [
          [full.copyWith(turnId: 'other-turn')],
          [full.copyWith(id: preview.id)],
          [full.copyWith(kind: TimelineKind.command)],
          [full.copyWith(agentMessagePhase: 'partial_answer')],
          [full.copyWith(text: 'truncated$codexTextTruncationMarker')],
          [full.copyWith(detailsItemId: 'another-preview')],
          [full, full],
          <TimelineEntry>[],
        ]) {
          expect(
            await read(invalid),
            isNull,
            reason: 'reject unverified detail',
          );
        }
        expect(controller.state.timeline, [preview]);
      },
    );

    test(
      'late detail is discarded even after reopening the same conversation',
      () async {
        final agent = _CopyDetailAgent([preview]);
        final controller = (await _createSubAgentHarness(
          agent: agent,
        )).controller;
        final pending = controller.textForCopyAtTurn('turn');
        await _waitUntil(() => agent.pending.isNotEmpty);
        controller.backToThreadList();
        controller.openThread(_SubAgentNavigationAgent.rootThread);
        await _waitUntil(
          () =>
              controller.state.activeThread?.id ==
                  _SubAgentNavigationAgent.rootThread.id &&
              !controller.state.loading,
        );
        agent.pending.single.complete(
          AgentHistoryDetails([finalRow.copyWith(id: 'full-reply-id')]),
        );
        expect(await pending, isNull);
        expect(controller.state.timeline, [preview]);
      },
    );
  });
  group('history edit', () {
    const target = _HistoryEditAgent.target;
    final photo = target.copyWith(attachments: [_HistoryEditAgent.image]);

    test(
      'an earlier edit replaces the suffix once and keeps the composer draft',
      () async {
        final agent = _HistoryEditAgent()..revertGate = Completer<void>();
        final c = (await _createSubAgentHarness(agent: agent)).controller;
        final original = c.state.timeline;
        c.setComposerDraft('稍后再做');
        expect(c.canEditUserMessage(target), isTrue);
        expect(c.canEditUserMessage(original.last), isFalse);
        expect(await c.editUserMessage(target, '   '), isFalse);
        expect(agent.calls, isEmpty);
        final send = c.editUserMessage(target, '换一个方向');
        await _waitUntil(() => agent.calls.length == 2);
        expect(c.state.timeline, original);
        expect(await c.editUserMessage(target, '重复点击'), isFalse);
        agent.revertGate!.complete();
        expect(await send, isTrue);
        expect(agent.calls, [
          'verify:root-thread:turn-2',
          'revert:root-thread:turn-2',
          'start:root-thread',
        ]);
        expect(c.state.timeline.take(2), original.take(2));
        expect(c.state.timeline, hasLength(3));
        expect(c.state.timeline.last.text, '换一个方向');
        expect(c.state.timeline.last.turnId, 'edited-turn');
        expect(c.state.activeTurnId, 'edited-turn');
        expect(c.state.activeThread?.id, _HistoryEditAgent.root.id);
        expect(c.state.composerDraft, '稍后再做');
        expect(c.canEditUserMessage(_HistoryEditAgent.first), isFalse);
        expect(c.state.submitting, isFalse);
      },
    );

    test(
      'editing the first message permits an empty retained history',
      () async {
        final agent = _HistoryEditAgent();
        final c = (await _createSubAgentHarness(agent: agent)).controller;
        expect(
          await c.editUserMessage(_HistoryEditAgent.first, '重新开始'),
          isTrue,
        );
        expect(agent.calls, [
          'verify:root-thread:turn-1',
          'revert:root-thread:turn-1',
          'start:root-thread',
        ]);
        expect(c.state.timeline.single.text, '重新开始');
        expect(c.state.timeline.single.kind, TimelineKind.userMessage);
        expect(c.state.olderTurnsCursor, isNull);
      },
    );

    test('original image is checked and sent with the replacement', () async {
      final host = _HistoryEditHost();
      final agent = _HistoryEditAgent(message: photo);
      final c = (await _createSubAgentHarness(
        agent: agent,
        host: host,
      )).controller;
      expect(await c.editUserMessage(photo, '看图'), isTrue);
      expect(host.checks, [
        ['/uploads/photo.png'],
      ]);
      expect(agent.startedText, '看图');
      final sent = agent.startedAttachments!.single;
      expect(sent.name, 'photo.png');
      expect(sent.remotePath, '/uploads/photo.png');
      expect(sent.mimeType, startsWith('image/'));
      expect(
        c.state.timeline.last.attachments.single.remotePath,
        sent.remotePath,
      );
    });

    test('keeps multiple images in order and renews history paging', () async {
      final host = _HistoryEditHost();
      final message = photo.copyWith(
        attachments: [
          _HistoryEditAgent.image,
          _HistoryEditAgent.image.copyWith(remotePath: '/uploads/other.png'),
        ],
      );
      final agent = _HistoryEditAgent(message: message)..editCursor = 'old';
      final c = (await _createSubAgentHarness(
        agent: agent,
        host: host,
      )).controller;
      final previous = _HistoryEditAgent.first.copyWith(
        id: 'previous',
        turnId: 'previous',
      );
      agent.refreshedPage = AgentSession(
        thread: _HistoryEditAgent.root,
        timeline: [previous, ...agent.history.take(2)],
        nextTurnsCursor: 'renewed',
        itemsView: 'items',
      );
      expect(await c.editUserMessage(message, '按顺序比较'), isTrue);
      expect(agent.startedAttachments!.map((a) => a.remotePath), [
        '/uploads/photo.png',
        '/uploads/other.png',
      ]);
      expect(c.state.olderTurnsCursor, 'renewed');
      expect(c.state.timeline.first.id, 'previous');
      expect(c.state.timeline.last.text, '按顺序比较');
      expect(c.state.timeline.any((e) => e.turnId == 'turn-3'), isFalse);
    });

    test('missing image prevents the destructive operation', () async {
      final host = _HistoryEditHost()..missing = true;
      final agent = _HistoryEditAgent(message: photo);
      final c = (await _createSubAgentHarness(
        agent: agent,
        host: host,
      )).controller;
      final original = c.state.timeline;
      expect(await c.editUserMessage(photo, '看图'), isFalse);
      expect(host.checks, [
        ['/uploads/photo.png'],
      ]);
      expect(agent.calls.where((s) => s.startsWith('revert:')), isEmpty);
      expect(agent.startedText, isNull);
      expect(c.state.timeline, original);
      expect(c.state.submitting, isFalse);
      expect(c.state.error, isNotEmpty);
    });

    test(
      'a changed remote image is never substituted for the selected one',
      () async {
        final host = _HistoryEditHost();
        final agent = _HistoryEditAgent(message: photo)
          ..remoteFirst = photo.copyWith(
            attachments: [
              _HistoryEditAgent.image.copyWith(remotePath: '/other/photo.png'),
            ],
          );
        final c = (await _createSubAgentHarness(
          agent: agent,
          host: host,
        )).controller;
        expect(await c.editUserMessage(photo, '看图'), isFalse);
        expect(agent.calls, ['verify:root-thread:turn-2']);
        expect(host.checks, isEmpty);
        expect(c.state.timeline, agent.history);
      },
    );

    test(
      'an image-only message can gain a caption without losing its image',
      () async {
        final original = photo.copyWith(text: '');
        final agent = _HistoryEditAgent(message: original);
        final c = (await _createSubAgentHarness(
          agent: agent,
          host: _HistoryEditHost(),
        )).controller;
        expect(await c.editUserMessage(original, '加上说明'), isTrue);
        expect(agent.startedText, '加上说明');
        expect(
          agent.startedAttachments!.single.remotePath,
          '/uploads/photo.png',
        );
      },
    );

    test(
      'steering and an unseen previous user item cannot delete earlier input',
      () async {
        final agent = _HistoryEditAgent(includeSteer: true);
        final c = (await _createSubAgentHarness(agent: agent)).controller;
        final steer = c.state.timeline.singleWhere((e) => e.id == 'steer');
        expect(c.canEditUserMessage(steer), isFalse);
        expect(await c.editUserMessage(steer, '修改引导'), isFalse);
        expect(agent.calls, isEmpty);
        agent.remoteFirst = target.copyWith(id: 'older-user-same-turn');
        expect(await c.editUserMessage(target, '修改可见首条'), isFalse);
        expect(agent.calls, ['verify:root-thread:turn-2']);
        expect(c.state.timeline, agent.history);
        expect(c.state.submitting, isFalse);
      },
    );

    test('server rejection preserves the conversation', () async {
      final agent = _HistoryEditAgent()..rejectRevert = true;
      final c = (await _createSubAgentHarness(agent: agent)).controller;
      final original = c.state.timeline;
      expect(await c.editUserMessage(target, '改文'), isFalse);
      expect(agent.calls, [
        'verify:root-thread:turn-2',
        'revert:root-thread:turn-2',
      ]);
      expect(c.state.timeline, original);
      expect(c.state.error, isNotEmpty);
      expect(c.state.submitting, isFalse);
    });

    for (final duringRevert in [false, true]) {
      test(
        'switching thread during ${duringRevert ? 'revert' : 'verification'} never sends to another conversation',
        () async {
          final gate = Completer<void>();
          final agent = _HistoryEditAgent()
            ..verifyGate = duringRevert ? null : gate
            ..revertGate = duringRevert ? gate : null;
          final c = (await _createSubAgentHarness(agent: agent)).controller;
          final send = c.editUserMessage(target, '仅原会话');
          await _waitUntil(() => agent.calls.length == (duringRevert ? 2 : 1));
          c.backToThreadList();
          c.openThread(_SubAgentNavigationAgent.childThread);
          await _waitUntil(
            () =>
                c.state.activeThread?.id == 'child-thread' && !c.state.loading,
          );
          final other = c.state.timeline;
          gate.complete();
          await send;
          expect(agent.startedText, isNull);
          expect(agent.calls.length, duringRevert ? 2 : 1);
          expect(c.state.activeThread?.id, 'child-thread');
          expect(c.state.timeline, other);
          expect(c.state.composerDraft, isEmpty);
          expect(c.state.submitting, isFalse);
        },
      );
    }

    for (final draft in ['', '其他草稿']) {
      test(
        'failed resend recovers text and image without restoring removed messages (draft: ${draft.isNotEmpty})',
        () async {
          final agent = _HistoryEditAgent(message: photo)..failSend = true;
          final c = (await _createSubAgentHarness(
            agent: agent,
            host: _HistoryEditHost(),
          )).controller;
          final prefix = c.state.timeline.take(2);
          c.setComposerDraft(draft);
          expect(await c.editUserMessage(photo, '未送达'), isTrue);
          expect(agent.startedText, '未送达');
          expect(c.state.timeline, prefix);
          expect(c.state.running, isFalse);
          expect(c.state.submitting, isFalse);
          expect(c.state.error, isNotEmpty);
          if (draft.isEmpty) {
            expect(c.state.composerDraft, '未送达');
            expect(c.state.attachments.single.remotePath, '/uploads/photo.png');
          } else {
            expect(c.state.composerDraft, draft);
            final pending = c.state.queuedMessages.single;
            expect(pending.text, '未送达');
            expect(pending.attachments.single.remotePath, '/uploads/photo.png');
            expect(pending.error, isNotEmpty);
          }
          expect(
            agent.calls.where((s) => s.startsWith('start:')),
            hasLength(1),
          );
        },
      );
    }
  });

  test(
    'fork opens an independent history, keeps source timeline and draft',
    () async {
      final agent = _ForkAgent();
      final harness = await _createSubAgentHarness(agent: agent);
      final controller = harness.controller;
      final source = controller.state.activeThread!;
      final original = controller.state.timeline;
      final turn = _ForkAgent.anchor.turnId;
      for (final status in ['', 'failed', 'inProgress', 'interrupted']) {
        expect(controller.canForkAtTurn('turn-$status'), isFalse);
      }
      expect(controller.canForkAtTurn('invented'), isFalse);
      expect(controller.canForkAtTurn('mixed'), isFalse);
      agent.supportsForkAtTurn = false;
      expect(controller.canForkAtTurn(turn), isFalse);
      agent.supportsForkAtTurn = true;
      expect(controller.canForkAtTurn(turn), isTrue);
      controller.setComposerDraft('source-only draft');
      final pending = controller.forkAtTurn(turn);
      await controller.forkAtTurn(turn);
      expect(agent.requests, [(source.id, turn)]);
      agent.result.complete(_ForkAgent.fork);
      await pending;
      await _waitUntil(
        () =>
            controller.state.activeThread?.id == _ForkAgent.fork.id &&
            !controller.state.loading,
      );
      expect(controller.state.composerDraft, isEmpty);
      expect(agent.renames, [(_ForkAgent.fork.id, 'Root thread (1)')]);
      expect(controller.state.activeThread?.title, 'Root thread (1)');
      expect(controller.state.timeline, [_ForkAgent.anchor]);
      expect(
        controller.state.threads.map((t) => t.id),
        containsAll([source.id, _ForkAgent.fork.id]),
      );
      controller.openThread(source);
      await _waitUntil(
        () =>
            controller.state.activeThread?.id == source.id &&
            !controller.state.loading,
      );
      expect(controller.state.composerDraft, 'source-only draft');
      expect(controller.state.timeline, original);
    },
  );

  test(
    'a late fork after back does not navigate or reuse source state',
    () async {
      final agent = _ForkAgent();
      final harness = await _createSubAgentHarness(agent: agent);
      final pending = harness.controller.forkAtTurn(_ForkAgent.anchor.turnId);
      await _waitUntil(() => agent.requests.isNotEmpty);
      harness.controller.backToThreadList();
      agent.result.complete(_ForkAgent.fork);
      await pending;
      expect(harness.controller.state.screen, AppScreen.threads);
      expect(harness.controller.state.activeThread, isNull);
      expect(agent.renames, [(_ForkAgent.fork.id, 'Root thread (1)')]);
      expect(
        harness.controller.state.threads.map((thread) => thread.id),
        contains(_ForkAgent.fork.id),
      );
    },
  );

  test('fork errors leave source intact and clear in-flight status', () async {
    final agent = _ForkAgent();
    final harness = await _createSubAgentHarness(agent: agent);
    final source = harness.controller.state.activeThread;
    final original = harness.controller.state.timeline;
    final pending = harness.controller.forkAtTurn(_ForkAgent.anchor.turnId);
    await _waitUntil(() => agent.requests.isNotEmpty);
    agent.result.completeError(StateError('服务端不支持从此轮分叉'));
    await pending;
    expect(harness.controller.state.activeThread, source);
    expect(harness.controller.state.timeline, original);
    expect(harness.controller.state.submitting, isFalse);
    expect(harness.controller.state.error, contains('分叉'));
  });

  test(
    'fork skips exact occupied numbers across metadata pages, continuing the source suffix',
    () async {
      const base = '安卓 Codex APP 这是没有被省略的完整标题';
      final agent = _ForkAgent(
        sourceTitle: '$base (4)',
        firstMatches: AgentThreadPage(
          threads: [
            for (var i = 0; i < 9; i++)
              AgentThread(
                id: 'noise-$i',
                title: 'other-$i',
                preview: '$base (7)',
              ),
            const AgentThread(id: 'five', title: '$base (5)'),
          ],
          nextCursor: 'p2',
        ),
        nextMatches: const AgentThreadPage(
          threads: [
            AgentThread(id: 'six', title: '$base (6)'),
            AgentThread(id: 'eight', title: '$base (8)'),
            AgentThread(id: 'similar', title: '$base (7) notes'),
          ],
        ),
      );
      final harness = await _createSubAgentHarness(agent: agent);
      agent.result.complete(_ForkAgent.fork);
      await harness.controller.forkAtTurn(_ForkAgent.anchor.turnId);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == _ForkAgent.fork.id &&
            !harness.controller.state.loading,
      );
      expect(agent.searchPages, [('$base (', null), ('$base (', 'p2')]);
      expect(agent.renames, [(_ForkAgent.fork.id, '$base (7)')]);
      expect(harness.controller.state.activeThread?.title, '$base (7)');
    },
  );

  test('fork rejects nonadvancing cursors before creating anything', () async {
    const repeated = AgentThreadPage(threads: [], nextCursor: 'same');
    final agent = _ForkAgent(firstMatches: repeated, nextMatches: repeated);
    final harness = await _createSubAgentHarness(agent: agent);
    await harness.controller.forkAtTurn(_ForkAgent.anchor.turnId);
    expect(agent.searchPages, hasLength(2));
    expect(agent.requests, isEmpty);
    expect(agent.renames, isEmpty);
    expect(harness.controller.state.error, contains('尚未创建'));
    expect(harness.controller.state.submitting, isFalse);
  });

  test(
    'back while allocating a fork name cancels before remote creation',
    () async {
      final agent = _ForkAgent()..pageGate = Completer<AgentThreadPage>();
      final harness = await _createSubAgentHarness(agent: agent);
      final pending = harness.controller.forkAtTurn(_ForkAgent.anchor.turnId);
      await _waitUntil(() => agent.searchPages.isNotEmpty);
      harness.controller.backToThreadList();
      agent.pageGate!.complete(const AgentThreadPage(threads: []));
      await pending;
      expect(agent.requests, isEmpty);
      expect(harness.controller.state.screen, AppScreen.threads);
    },
  );

  test(
    'rename failure opens the already created fork and explains recovery',
    () async {
      final agent = _ForkAgent(failRename: true);
      final harness = await _createSubAgentHarness(agent: agent);
      agent.result.complete(_ForkAgent.fork);
      await harness.controller.forkAtTurn(_ForkAgent.anchor.turnId);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == _ForkAgent.fork.id &&
            !harness.controller.state.loading,
      );
      expect(agent.requests, hasLength(1));
      expect(agent.renames, [(_ForkAgent.fork.id, 'Root thread (1)')]);
      expect(
        harness.controller.state.activeThread?.title,
        _ForkAgent.fork.title,
      );
      expect(harness.controller.state.error, contains('无需再次分叉'));
    },
  );

  test(
    'server ordering preserves live sessions and local runtime slots',
    () async {
      final localLinux = localLinuxProfile(_localLinuxInstance);
      final localWindows = localWindowsProfile();
      final third = _secondProfile.copyWith(id: 'third', name: 'Third');
      final harness = await _createSubAgentHarness(
        storedProfiles: StoredProfiles(
          profiles: [
            _firstProfile.copyWith(workspacePromptShown: true),
            localLinux,
            _secondProfile,
            localWindows,
            third,
          ],
          selectedProfileId: 'first',
          composerDrafts: {
            threadPreferenceKey('first', AgentKind.codex, 'other'):
                'saved draft',
          },
        ),
      );
      final before = harness.controller.state;
      final drafts = harness.store.value.composerDrafts;
      final intent = harness.controller.backgroundConnectionIntent;
      await harness.controller.moveServer('first');

      expect(harness.controller.state.profiles.map((p) => p.id), [
        'second',
        localLinux.id,
        'third',
        localWindows.id,
        'first',
      ]);
      expect(
        harness.store.value.profiles,
        normalizeStoredProfiles(
          StoredProfiles(profiles: harness.controller.state.profiles),
        ).profiles,
      );
      expect(
        harness.controller.state.copyWith(profiles: before.profiles),
        before,
      );
      expect(
        harness.controller.backgroundConnectionIntent.signature,
        intent.signature,
      );
      expect(
        harness.connections.states['first']?.phase,
        ConnectionPhase.connected,
      );
      expect(harness.store.value.composerDrafts, drafts);
      expect(harness.store.value.selectedProfileId, 'first');

      await harness.controller.moveServer('first', beforeProfileId: 'second');
      expect(harness.controller.state.profiles, before.profiles);
      expect(
        harness.store.value.profiles,
        normalizeStoredProfiles(
          StoredProfiles(profiles: before.profiles),
        ).profiles,
      );
    },
  );

  test('server ordering ignores invalid, local and unchanged moves', () async {
    final local = localLinuxProfile(_localLinuxInstance);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [_firstProfile, local, _secondProfile]),
    );
    final connections = ServerConnectionManager();
    final controller = AppController(store, connections);
    addTearDown(() async {
      controller.dispose();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    final before = controller.state;
    final writes = store.writes.length;
    await controller.moveServer('missing');
    await controller.moveServer(local.id);
    await controller.moveServer('first', beforeProfileId: 'first');
    await controller.moveServer('first', beforeProfileId: local.id);
    await controller.moveServer('first', beforeProfileId: 'missing');
    await controller.moveServer('first', beforeProfileId: 'second');
    await controller.moveServer('second');
    expect(controller.state, before);
    expect(store.writes.length, writes);
  });

  test(
    'rapid server moves serialize saves without losing profile edits',
    () async {
      final store = _BlockingFirstSaveProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile, _secondProfile],
          selectedProfileId: 'first',
        ),
      );
      final connections = ServerConnectionManager();
      final controller = AppController(store, connections);
      addTearDown(() async {
        controller.dispose();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      final firstMove = controller.moveServer(
        'second',
        beforeProfileId: 'first',
      );
      await store.firstSaveStarted.future;
      final secondMove = controller.moveServer(
        'first',
        beforeProfileId: 'second',
      );
      final edit = controller.saveProfile(
        _firstProfile.copyWith(name: 'Renamed'),
      );
      await Future<void>.delayed(Duration.zero);
      expect(store.maximumActiveSaves, 1);
      store.releaseFirstSave.complete();
      await Future.wait([firstMove, secondMove, edit]);
      expect(store.value.profiles.map((p) => p.id), ['first', 'second']);
      expect(store.value.profiles.first.name, 'Renamed');
      expect(store.value.profiles.first.password, _firstProfile.password);
      expect(store.maximumActiveSaves, 1);
    },
  );

  test('persists OpenCode selection for the native Windows profile', () async {
    final profile = localWindowsProfile();
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final connections = ServerConnectionManager(
      clientFactory: _FingerprintClient.new,
    );
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => _FailingTurnAgent(),
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);

    controller.selectAgent(AgentKind.openCode);
    await _waitUntil(
      () =>
          controller.state.activeAgent == AgentKind.openCode &&
          store.value.profiles.single.activeAgent == AgentKind.openCode,
    );

    expect(controller.state.error, isNull);
  });

  test(
    'selecting OpenCode on native Windows opens its runtime setup prompt',
    () async {
      final profile = localWindowsProfile();
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FingerprintClient();
      final connections = ServerConnectionManager(clientFactory: () => host);
      await connections.connect(profile);
      final openCode = _RuntimeAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) =>
            kind == AgentKind.openCode ? openCode : _FailingTurnAgent(),
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      controller.selectAgent(AgentKind.openCode);
      await _waitUntil(
        () => controller.state.remoteSetup?.agent == AgentKind.openCode,
      );

      expect(openCode.inspectCalls, 1);
      expect(controller.state.remoteSetup?.title, '安装 Windows 原生 OpenCode');
      expect(controller.state.activeAgent, AgentKind.openCode);
      expect(controller.state.error, isNull);
    },
  );

  for (final existingVersion in <String?>[null, '2.1.292', '2.1.293']) {
    test(
      'Claude selection prompts before installing (initial $existingVersion)',
      () async {
        final profile = _firstProfile.copyWith(
          workspacePromptShown: true,
          claudeCodeVersion: '2.1.293',
        );
        final store = _MemoryProfileStore(
          StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
        );
        final connections = ServerConnectionManager(
          clientFactory: _FingerprintClient.new,
        );
        await connections.connect(profile);
        final claude = _RuntimeAgent(runtimeKind: AgentKind.claudeCode)
          ..initialClaudeVersion = existingVersion;
        final agents = AgentConnectionManager(
          connections,
          clientFactory: (kind) =>
              kind == AgentKind.claudeCode ? claude : _FailingTurnAgent(),
        );
        final controller = AppController(store, connections, agents);
        addTearDown(() async {
          controller.dispose();
          await agents.close();
          await connections.close();
        });
        await _waitUntilInitialized(controller);
        controller.selectAgent(AgentKind.claudeCode);
        await _waitUntil(
          () => controller.state.remoteSetup?.agent == AgentKind.claudeCode,
        );
        final prompt = controller.state.remoteSetup!;
        expect(prompt.title, switch (existingVersion) {
          null => '安装 Claude Code',
          '2.1.293' => '安装 Claude Code 连接组件',
          _ => '切换 Claude Code 版本',
        });
        expect(prompt.targetVersion, '2.1.293');
        expect(prompt.detail, contains('确认后'));
        expect(claude.installCalls, 0);
        controller.cancelRemoteSetup();
        expect(controller.state.remoteSetup, isNull);
        expect(claude.installCalls, 0);
        expect(claude.connected, isFalse);
        if (existingVersion == null) {
          controller.selectAgent(AgentKind.claudeCode);
          await _waitUntil(() => controller.state.remoteSetup != null);
          expect(claude.inspectCalls, 2);
          await controller.installRemoteSetup('');
          expect(claude.installCalls, 1);
          expect(claude.inspectedVersions, ['2.1.293', '2.1.293', '2.1.293']);
          expect(claude.connected, isTrue);
          expect(controller.state.remoteSetup, isNull);
        }
      },
    );
  }

  test(
    'local Linux connect starts once and persists the fixed profile',
    () async {
      final store = _MemoryProfileStore(const StoredProfiles());
      final host = _FingerprintClient();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _FailingTurnAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final runtime = _FakeLocalLinuxRuntime();
      final controller = AppController(
        store,
        connections,
        agents,
        null,
        null,
        null,
        runtime,
      );
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      final connect = controller.connectLocalLinux();
      await _waitUntil(
        () => controller.state.connection.phase == ConnectionPhase.probing,
      );

      expect(runtime.startCalls, 1);
      expect(controller.state.connection.phase, ConnectionPhase.probing);
      expect(controller.state.pendingFingerprint, isNull);
      expect(store.value.profiles.single.id, localLinuxProfileId);
      expect(store.value.profiles.single.approvalMode, ApprovalMode.fullAccess);
      host.fingerprint.complete('SHA256:local');
      await connect;
      expect(controller.state.pendingFingerprint, 'SHA256:local');
    },
  );

  test('disconnecting local Linux also stops the embedded runtime', () async {
    final profile = localLinuxProfile(
      _localLinuxInstance,
    ).copyWith(hostFingerprint: 'SHA256:local');
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _FingerprintClient();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _FailingTurnAgent();
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final runtime = _FakeLocalLinuxRuntime();
    final controller = AppController(
      store,
      connections,
      agents,
      null,
      null,
      null,
      runtime,
    );
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.disconnectProfile(profile.id);

    expect(runtime.startCalls, 1);
    expect(runtime.stopCalls, 1);
    expect(controller.state.connection.phase, ConnectionPhase.disconnected);
  });

  test(
    'reuses the connected Agent snapshot when re-entering a server',
    () async {
      final profile = _firstProfile.copyWith(workspacePromptShown: true);
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FingerprintClient();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _FailingTurnAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });

      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      await controller.ensureActiveAgent();

      expect(agent.connectCount, 1);
      expect(agent.listThreadsCount, 1);
      expect(agent.listModelsCount, 1);

      controller.backToServers();
      controller.selectProfile(profile.id);
      await _waitUntil(() => controller.state.screen == AppScreen.threads);
      await _drainAsyncWork();

      expect(agent.connectCount, 1);
      expect(agent.listThreadsCount, 1);
      expect(agent.listModelsCount, 1);
      expect(controller.state.threads, contains(_FailingTurnAgent.thread));
    },
  );

  test(
    'background heartbeat keeps retained host and Agent lanes alive',
    () async {
      final profile = _firstProfile.copyWith(workspacePromptShown: true);
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FingerprintClient();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _FailingTurnAgent();
      final diagnostics = _RecordingDiagnosticLogger();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents, diagnostics);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });

      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      await controller.ensureActiveAgent();
      diagnostics.records.clear();
      await controller.keepAliveRetainedConnections();

      expect(host.keepAliveCount, 1);
      expect(agent.keepAliveCount, 1);
      expect(
        diagnostics.records.where((record) => record.contains(' Heartbeat ')),
        isEmpty,
      );
    },
  );

  test(
    'recent-task shutdown disconnects retained host and Agent lanes',
    () async {
      final profile = _firstProfile.copyWith(workspacePromptShown: true);
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FingerprintClient();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _FailingTurnAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });

      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      await controller.ensureActiveAgent();
      await controller.shutdownForTaskRemoval();

      expect(host.connected, isFalse);
      expect(agent.connected, isFalse);
      expect(controller.backgroundConnectionIntent.isEmpty, isTrue);
      expect(controller.state.connection.phase, ConnectionPhase.disconnected);
    },
  );

  test(
    'background heartbeat propagates a lane failure for native logs',
    () async {
      final profile = _firstProfile.copyWith(workspacePromptShown: true);
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FingerprintClient(
        keepAliveError: StateError('socket aborted'),
      );
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _FailingTurnAgent();
      final diagnostics = _RecordingDiagnosticLogger();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents, diagnostics);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });

      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      await controller.ensureActiveAgent();
      diagnostics.records.clear();

      await expectLater(
        controller.keepAliveRetainedConnections(heartbeatSequence: 42),
        throwsA(isA<StateError>()),
      );
      expect(host.keepAliveCount, 1);
      expect(agent.keepAliveCount, 1);
      expect(
        diagnostics.records,
        contains(contains('WARN Heartbeat lane_failed sequence=42 lane=host')),
      );
    },
  );

  test(
    'Agent stderr is logged without replacing the thread-page status',
    () async {
      final profile = _firstProfile.copyWith(workspacePromptShown: true);
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FingerprintClient();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _EventAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });

      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      await controller.ensureActiveAgent();

      agent.emit(
        const RemoteAgentDiagnostic(
          '2026-08-10 ERROR codex_app_server',
          isStderr: true,
        ),
      );
      await _drainAsyncWork();
      expect(controller.state.diagnostic, isNull);

      agent.emit(
        const RemoteAgentDiagnostic(
          'Codex SSH transport_error detail=socket aborted',
          isTransport: true,
        ),
      );
      await _drainAsyncWork();
      expect(controller.state.diagnostic, isNull);

      agent.emit(const RemoteAgentDiagnostic('Agent status changed'));
      await _drainAsyncWork();
      expect(controller.state.diagnostic, 'Agent status changed');
    },
  );

  test(
    'does not steer a running turn when collaboration diagnostics are emitted',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _AttachmentHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _EventSteeringAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(_firstProfile);
      await controller.ensureActiveAgent();
      controller.openThread(_SteeringAgent.activeThread);
      await _waitUntil(
        () =>
            controller.state.activeThread?.id ==
                _SteeringAgent.activeThread.id &&
            controller.state.running,
      );

      agent.emit(
        const RemoteAgentDiagnostic(
          'ERROR unrelated stderr diagnostic',
          isStderr: true,
        ),
      );
      await _drainAsyncWork();
      expect(agent.steerCallCount, 0);

      agent.emit(
        const RemoteAgentDiagnostic(
          'ERROR codex_core::tools::router: error=failed to parse function '
          'arguments: missing field `message` at line 1 column 2',
          isStderr: true,
        ),
      );
      await _drainAsyncWork();

      expect(agent.interruptedThreadId, isNull);
      expect(agent.interruptedTurnId, isNull);
      expect(controller.state.running, isTrue);
      expect(controller.state.activeTurnId, 'turn-running');
      expect(controller.state.turnTiming?.stopped, isFalse);
      expect(controller.state.error, isNull);
      expect(agent.steerCallCount, 0);

      agent.emit(
        RemoteAgentNotification(
          CodexRpcNotification(
            generation: 1,
            sequence: 1,
            raw: const <String, Object?>{
              'method': 'turn/completed',
              'params': <String, Object?>{},
            },
            method: 'turn/completed',
            params: const <String, Object?>{
              'threadId': 'active-thread',
              'turn': <String, Object?>{
                'id': 'turn-running',
                'status': 'completed',
              },
            },
            isKnown: true,
          ),
        ),
      );
      await _waitUntil(() => !controller.state.running);
      agent.emit(
        const RemoteAgentDiagnostic(
          'ERROR codex_core::tools::router: error=failed to parse function '
          'arguments: missing field `target` at line 1 column 2',
          isStderr: true,
        ),
      );
      await _drainAsyncWork();
      expect(agent.steerCallCount, 0);
    },
  );

  test(
    'marks a child agent completed while its parent turn remains active',
    () async {
      final harness = await _createSubAgentHarness(
        agent: _SubAgentEventAgent(),
      );
      final agent = harness.agent as _SubAgentEventAgent;
      expect(harness.controller.state.running, isTrue);
      expect(
        harness.controller.state.activeTurnId,
        _SubAgentEventAgent._parentTurnId,
      );

      agent.emit(
        RemoteAgentNotification(
          CodexRpcNotification(
            generation: 1,
            sequence: 1,
            raw: const <String, Object?>{
              'method': 'turn/completed',
              'params': <String, Object?>{},
            },
            method: 'turn/completed',
            params: const <String, Object?>{
              'threadId': _SubAgentEventAgent._childThreadA,
              'turn': <String, Object?>{
                'id': 'child-turn-a',
                'status': 'completed',
              },
            },
            isKnown: true,
          ),
        ),
      );
      await _waitUntil(
        () =>
            harness.controller.state.timeline
                .firstWhere(
                  (entry) =>
                      entry.subAgentThreadId ==
                      _SubAgentEventAgent._childThreadA,
                )
                .status ==
            'completed',
      );

      final childA = harness.controller.state.timeline.firstWhere(
        (entry) => entry.subAgentThreadId == _SubAgentEventAgent._childThreadA,
      );
      final childB = harness.controller.state.timeline.firstWhere(
        (entry) => entry.subAgentThreadId == _SubAgentEventAgent._childThreadB,
      );
      expect(childA.status, 'completed');
      expect(childB.status, 'running');
      expect(harness.controller.state.running, isTrue);
      expect(
        harness.controller.state.activeTurnId,
        _SubAgentEventAgent._parentTurnId,
      );
    },
  );

  test(
    'loads and merges the next thread-list page for the active lane',
    () async {
      final harness = await _createSubAgentHarness(
        agent: _PaginatedThreadAgent(),
      );
      harness.controller.backToThreadList();
      await _waitUntil(
        () => harness.controller.state.screen == AppScreen.threads,
      );

      await harness.controller.loadMoreThreads();

      expect(
        harness.controller.state.agentThreadLists.values.single.map(
          (thread) => thread.id,
        ),
        <String>['root-thread', 'child-thread'],
      );
      expect(harness.controller.activeThreadListHasMore, isFalse);
    },
  );

  test(
    'fresh duplicate timestamps reorder merged pages without duplicates',
    () async {
      final agent = _PaginatedThreadAgent(
        firstPage: const AgentThreadPage(
          threads: [
            AgentThread(id: 'root-thread', updatedAt: 2000000000),
            AgentThread(id: 'recent-thread', updatedAt: 2000003600),
          ],
          nextCursor: 'page-2',
        ),
        secondPage: const AgentThreadPage(
          threads: [
            AgentThread(id: 'root-thread', updatedAt: 2000007200000),
            AgentThread(id: 'older-thread', updatedAt: 1999996400),
          ],
        ),
      );
      final harness = await _createSubAgentHarness(agent: agent);
      harness.controller.backToThreadList();
      await harness.controller.loadMoreThreads();
      expect(
        harness.controller.state.agentThreadLists.values.single.map(
          (thread) => thread.id,
        ),
        ['root-thread', 'recent-thread', 'older-thread'],
      );
      expect(harness.controller.state.threads.first.updatedAt, 2000007200000);
      expect(harness.controller.activeThreadListHasMore, isFalse);
    },
  );

  test(
    'clears the work diagnostic when returning to the thread list',
    () async {
      final agent = _ThreadMutationAgent();
      final harness = await _createSubAgentHarness(agent: agent);

      await harness.controller.compactActiveThread();

      expect(agent.compactedThreadId, _SubAgentNavigationAgent.rootThread.id);
      expect(harness.controller.state.diagnostic, '已开始压缩会话上下文');

      harness.controller.backToThreadList();

      expect(harness.controller.state.screen, AppScreen.threads);
      expect(harness.controller.state.diagnostic, isNull);
    },
  );

  test('waits for initialization before applying a profile save', () async {
    final store = _GatedLoadProfileStore();
    final connections = ServerConnectionManager();
    final controller = AppController(store, connections);
    addTearDown(() async {
      controller.dispose();
      await connections.close();
    });

    final pendingSave = controller.saveProfile(_secondProfile);
    await Future<void>.delayed(Duration.zero);
    expect(store.writes, isEmpty);

    store.loadResult.complete(
      const StoredProfiles(
        profiles: [_firstProfile],
        selectedProfileId: 'first',
      ),
    );
    await pendingSave;

    expect(store.value.profiles.map((profile) => profile.id), [
      'first',
      'second',
    ]);
    expect(controller.state.profiles, hasLength(2));
  });

  test('serializes writes so an older snapshot cannot finish last', () async {
    final store = _BlockingFirstSaveProfileStore(const StoredProfiles());
    final connections = ServerConnectionManager();
    final controller = AppController(store, connections);
    addTearDown(() async {
      controller.dispose();
      await connections.close();
    });
    await _waitUntilInitialized(controller);

    final firstSave = controller.saveProfile(_firstProfile);
    await store.firstSaveStarted.future;
    final secondSave = controller.saveProfile(_secondProfile);
    await Future<void>.delayed(Duration.zero);

    expect(store.saveCalls, 1);
    expect(store.maximumActiveSaves, 1);

    store.releaseFirstSave.complete();
    await Future.wait([firstSave, secondSave]);

    expect(store.saveCalls, 2);
    expect(store.maximumActiveSaves, 1);
    expect(store.value.profiles.map((profile) => profile.id), [
      'first',
      'second',
    ]);
  });

  test('deleting a profile removes only its scoped persisted data', () async {
    final store = _MemoryProfileStore(
      StoredProfiles(
        profiles: const [_firstProfile, _secondProfile],
        selectedProfileId: 'first',
        composerDrafts: {
          threadPreferenceKey('first', AgentKind.codex, 'thread'): 'first',
          'first\u0000legacy-thread': 'legacy',
          threadPreferenceKey('second', AgentKind.codex, 'thread'): 'second',
        },
        threadModelPreferences: {
          threadPreferenceKey('first', AgentKind.openCode, 'thread'):
              const ThreadModelPreference(model: 'first-model'),
          threadPreferenceKey('second', AgentKind.openCode, 'thread'):
              const ThreadModelPreference(model: 'second-model'),
        },
        completedTurnTimings: {
          threadPreferenceKey(
            'first',
            AgentKind.codex,
            'thread',
          ): const TurnTiming(
            threadId: 'thread',
            startedAtMillis: 1,
            completedAtMillis: 2,
          ),
          threadPreferenceKey(
            'second',
            AgentKind.codex,
            'thread',
          ): const TurnTiming(
            threadId: 'thread',
            startedAtMillis: 3,
            completedAtMillis: 4,
          ),
        },
      ),
    );
    final connections = ServerConnectionManager();
    final controller = AppController(store, connections);
    addTearDown(() async {
      controller.dispose();
      await connections.close();
    });
    await _waitUntilInitialized(controller);

    await controller.deleteProfile('first');

    final expectedSecond = normalizeStoredProfiles(
      StoredProfiles(profiles: const [_secondProfile]),
    ).profiles.single;
    expect(store.value.profiles, [expectedSecond]);
    _expectNoProfileData(store.value, 'first');
    expect(
      store.value.composerDrafts.keys.any(
        (key) => key.startsWith('second\u0000'),
      ),
      isTrue,
    );
    expect(
      store.value.threadModelPreferences.keys.any(
        (key) => key.startsWith('second\u0000'),
      ),
      isTrue,
    );
    expect(
      store.value.completedTurnTimings.keys.any(
        (key) => key.startsWith('second\u0000'),
      ),
      isTrue,
    );
  });

  test('connection identity changes clear scoped data atomically', () async {
    final draftKey = threadPreferenceKey('first', AgentKind.codex, 'thread');
    final store = _MemoryProfileStore(
      StoredProfiles(
        profiles: const [_firstProfile],
        selectedProfileId: 'first',
        composerDrafts: {draftKey: 'draft'},
        threadModelPreferences: {
          draftKey: const ThreadModelPreference(model: 'model'),
        },
        completedTurnTimings: {
          draftKey: const TurnTiming(
            threadId: 'thread',
            startedAtMillis: 1,
            completedAtMillis: 2,
          ),
        },
      ),
    );
    final connections = ServerConnectionManager();
    final controller = AppController(store, connections);
    addTearDown(() async {
      controller.dispose();
      await connections.close();
    });
    await _waitUntilInitialized(controller);

    await controller.saveProfile(_firstProfile.copyWith(name: 'Renamed'));
    expect(store.value.composerDrafts[draftKey], 'draft');

    await controller.saveProfile(
      _firstProfile.copyWith(host: 'replacement.example'),
    );

    expect(store.writes.last.profiles.single.host, 'replacement.example');
    expect(store.writes.last.profiles.single.hostFingerprint, isEmpty);
    _expectNoProfileData(store.writes.last, 'first');
  });

  test('fingerprint confirmation keeps newer display-only edits', () async {
    final profile = _firstProfile.copyWith(hostFingerprint: '');
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final client = _FingerprintClient();
    final connections = ServerConnectionManager(clientFactory: () => client);
    final controller = AppController(store, connections);
    addTearDown(() async {
      controller.dispose();
      await connections.close();
    });
    await _waitUntilInitialized(controller);

    final pendingConnect = controller.requestConnect(profile);
    await Future<void>.delayed(Duration.zero);
    await controller.saveProfile(profile.copyWith(name: 'Renamed'));
    client.fingerprint.complete('SHA256:verified');
    await pendingConnect;

    expect(controller.state.pendingFingerprint, 'SHA256:verified');
    await controller.confirmFingerprint();

    expect(store.value.profiles.single.name, 'Renamed');
    expect(store.value.profiles.single.hostFingerprint, 'SHA256:verified');
    expect(controller.state.connection.phase, ConnectionPhase.connected);
  });

  test('changed host fingerprint can be confirmed and replaced', () async {
    const actualFingerprint = 'SHA256:replacement';
    final store = _MemoryProfileStore(
      const StoredProfiles(
        profiles: [_firstProfile],
        selectedProfileId: 'first',
      ),
    );
    final connectFingerprints = <String>[];
    final connections = ServerConnectionManager(
      clientFactory: () =>
          _ChangedFingerprintClient(actualFingerprint, connectFingerprints),
    );
    final controller = AppController(store, connections);
    addTearDown(() async {
      controller.dispose();
      await connections.close();
    });
    await _waitUntilInitialized(controller);

    await controller.requestConnect(_firstProfile);

    expect(controller.state.pendingFingerprint, actualFingerprint);
    expect(controller.state.error, isNull);
    expect(store.value.profiles.single.hostFingerprint, 'SHA256:first');

    controller.cancelFingerprint();
    expect(controller.state.pendingFingerprint, isNull);
    expect(store.value.profiles.single.hostFingerprint, 'SHA256:first');

    await controller.requestConnect(_firstProfile);
    await controller.confirmFingerprint();

    expect(store.value.profiles.single.hostFingerprint, actualFingerprint);
    expect(controller.state.pendingFingerprint, isNull);
    expect(controller.state.connection.phase, ConnectionPhase.connected);
    expect(connectFingerprints, [
      'SHA256:first',
      'SHA256:first',
      actualFingerprint,
    ]);
  });

  test('reflects server metrics and clears them after disconnect', () async {
    const metrics = ServerMetrics(
      cpuPercent: 28,
      memoryPercent: 46,
      diskPercent: 64,
      sampledAtEpochMillis: 123,
    );
    final store = _MemoryProfileStore(
      const StoredProfiles(
        profiles: [_firstProfile],
        selectedProfileId: 'first',
      ),
    );
    final client = _FingerprintClient(metrics: metrics);
    final connections = ServerConnectionManager(clientFactory: () => client);
    final controller = AppController(store, connections);
    addTearDown(() async {
      controller.dispose();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(_firstProfile);

    await controller.refreshServerMetrics(_firstProfile.id);

    expect(client.metricsReadCount, 1);
    expect(controller.state.serverMetrics[_firstProfile.id], metrics);

    await controller.disconnectProfile(_firstProfile.id);
    expect(controller.state.serverMetrics, isNot(contains(_firstProfile.id)));
  });

  test('retains server metrics across an automatic reconnect', () async {
    const metrics = ServerMetrics(
      cpuPercent: 31,
      memoryPercent: 52,
      diskPercent: 67,
      sampledAtEpochMillis: 456,
    );
    final store = _MemoryProfileStore(
      const StoredProfiles(
        profiles: [_firstProfile],
        selectedProfileId: 'first',
      ),
    );
    final host = _ReconnectableHost(metrics: metrics);
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _FailingTurnAgent();
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final controller = AppController(
      store,
      connections,
      agents,
      null,
      const <Duration>[Duration.zero],
    );
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(_firstProfile);
    await _waitUntil(
      () =>
          agent.listThreadsCount == 1 &&
          controller.state.agentLoadingStates[const AgentConnectionKey(
                profileId: 'first',
                agent: AgentKind.codex,
              )] ==
              false,
    );
    await controller.refreshServerMetrics(_firstProfile.id);
    expect(controller.state.serverMetrics[_firstProfile.id], metrics);

    host.drop(StateError('network switched'));
    await _waitUntil(
      () =>
          host.connectCount == 2 &&
          controller.state.connectionStates[_firstProfile.id]?.phase ==
              ConnectionPhase.connected,
    );
    expect(controller.state.serverMetrics[_firstProfile.id], metrics);
    expect(
      agent.listThreadsCount,
      1,
      reason: 'a cached thread list must not reload after background recovery',
    );

    await controller.disconnectProfile(_firstProfile.id);
    expect(controller.state.serverMetrics, isNot(contains(_firstProfile.id)));
  });

  test('keeps metrics failures out of the app-level error', () async {
    final store = _MemoryProfileStore(
      const StoredProfiles(
        profiles: [_firstProfile],
        selectedProfileId: 'first',
      ),
    );
    final client = _FingerprintClient(metricsError: StateError('资源采样失败'));
    final connections = ServerConnectionManager(clientFactory: () => client);
    final controller = AppController(store, connections);
    addTearDown(() async {
      controller.dispose();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(_firstProfile);

    await controller.refreshServerMetrics(_firstProfile.id);

    expect(controller.state.connection.phase, ConnectionPhase.connected);
    expect(controller.state.error, isNull);
    expect(
      controller.state.serverMetrics[_firstProfile.id]?.error,
      contains('资源采样失败'),
    );
  });

  test('stops Agent before SSH and unblocks a host-bound Agent', () async {
    final store = _MemoryProfileStore(
      const StoredProfiles(
        profiles: [_firstProfile],
        selectedProfileId: 'first',
      ),
    );
    final host = _FingerprintClient();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _HostBoundDisconnectAgent();
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(_firstProfile);
    await agents.connect(_firstProfile, AgentKind.codex);

    await controller
        .disconnectProfile(_firstProfile.id)
        .timeout(const Duration(seconds: 1));

    expect(agent.hostWasConnectedWhenDisconnectStarted, isTrue);
    expect(host.isConnected, isFalse);
    expect(agent.isConnected, isFalse);
    expect(
      controller.state.connectionStates[_firstProfile.id]?.phase,
      ConnectionPhase.disconnected,
    );
  });

  test(
    'host loss automatically reconnects and ignores the stale Agent load',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _ReconnectableHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _BlockingThreadListAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      await controller.requestConnect(_firstProfile);
      final key = const AgentConnectionKey(
        profileId: 'first',
        agent: AgentKind.codex,
      );
      await _waitUntil(
        () =>
            agent.threadListCalls == 1 &&
            controller.state.agentLoadingStates[key] == true,
      );

      host.drop(StateError('network switched'));
      await _waitUntil(
        () =>
            host.connectCount == 2 &&
            agent.connectCount == 2 &&
            agent.threadListCalls == 2 &&
            controller.state.connectionStates[_firstProfile.id]?.phase ==
                ConnectionPhase.connected &&
            controller.state.agentLoadingStates[key] == false &&
            !controller.state.loading,
      );

      expect(agent.disconnectCount, greaterThanOrEqualTo(1));
      expect(controller.state.agentLoadingStates[key], isFalse);
      expect(controller.state.threads, [_FailingTurnAgent.thread]);
      expect(controller.state.error, isNull);

      agent.firstThreadList.complete(
        const AgentThreadPage(
          threads: <AgentThread>[
            AgentThread(id: 'stale', title: 'Stale result'),
          ],
        ),
      );
      await _drainAsyncWork();

      expect(controller.state.threads, [_FailingTurnAgent.thread]);
      expect(controller.state.agentLoadingStates[key], isFalse);
      expect(controller.state.error, isNull);
    },
  );

  test(
    'sticky service restart restores SSH and Agent while headless',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _ReconnectableHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _FailingTurnAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(
        store,
        connections,
        agents,
        null,
        const <Duration>[Duration.zero],
        const BackgroundConnectionIntent(
          hostProfileIds: <String>['first'],
          agentConnectionKeys: <String>['first\u0000codex'],
        ),
      );
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });

      await _waitUntil(
        () =>
            host.connectCount == 1 &&
            agent.connectCount == 1 &&
            controller.state.connectionStates['first']?.phase ==
                ConnectionPhase.connected &&
            controller
                    .state
                    .agentConnectionStates[const AgentConnectionKey(
                      profileId: 'first',
                      agent: AgentKind.codex,
                    )]
                    ?.phase ==
                ConnectionPhase.connected,
      );

      expect(controller.state.screen, AppScreen.servers);
      expect(controller.backgroundConnectionIntent.hostProfileIds, ['first']);
      expect(controller.backgroundConnectionIntent.agentConnectionKeys, [
        'first\u0000codex',
      ]);

      await controller.disconnectProfile('first');
      expect(controller.backgroundConnectionIntent.isEmpty, isTrue);
    },
  );

  test(
    'host loss reconnects the Agent and resumes the visible thread',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _ReconnectableHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _FailingTurnAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(
        store,
        connections,
        agents,
        null,
        const <Duration>[Duration.zero],
      );
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      await controller.requestConnect(_firstProfile);
      final key = const AgentConnectionKey(
        profileId: 'first',
        agent: AgentKind.codex,
      );
      await _waitUntil(
        () =>
            controller.state.agentConnectionStates[key]?.phase ==
                ConnectionPhase.connected &&
            controller.state.agentLoadingStates[key] == false,
      );
      controller.openThread(_FailingTurnAgent.thread);
      await _waitUntil(
        () =>
            controller.state.screen == AppScreen.work &&
            controller.state.activeThread?.id == _FailingTurnAgent.thread.id &&
            agent.resumeCalls == 1 &&
            !controller.state.loading,
      );

      host.drop(StateError('mobile network changed'));

      await _waitUntil(
        () =>
            host.connectCount == 2 &&
            agent.connectCount == 2 &&
            agent.resumeCalls == 2 &&
            controller.state.connectionStates[_firstProfile.id]?.phase ==
                ConnectionPhase.connected &&
            controller.state.agentConnectionStates[key]?.phase ==
                ConnectionPhase.connected &&
            !controller.state.loading,
      );
      expect(controller.state.screen, AppScreen.work);
      expect(controller.state.activeThread?.id, _FailingTurnAgent.thread.id);
      expect(controller.state.timeline, _FailingTurnAgent.initialTimeline);
      expect(controller.state.error, isNull);

      await controller.disconnectProfile(_firstProfile.id);
      await _drainAsyncWork();
      expect(
        host.connectCount,
        2,
        reason: 'explicit disconnect must cancel recovery',
      );
      expect(
        controller.state.connectionStates[_firstProfile.id]?.phase,
        ConnectionPhase.disconnected,
      );
    },
  );

  test('local attachment preparation is bounded and does not upload', () async {
    final host = _AttachmentHost();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agents = AgentConnectionManager(connections);
    final controller = AppController(
      _MemoryProfileStore(const StoredProfiles()),
      connections,
      agents,
    );
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    LocalAttachmentUpload file(int bytes, {String? text}) =>
        LocalAttachmentUpload(
          name: 'same-name.dat',
          bytes: Uint8List(bytes),
          mimeType: text == null ? 'application/octet-stream' : 'text/plain',
          textContent: text,
        );
    final staged = controller.prepareLocalAttachments([file(1), file(1)]);
    expect(staged.map((a) => a.id).toSet(), hasLength(2));
    expect(staged.every((a) => a.remotePath.isEmpty), isTrue);
    expect(controller.state.attachments, isEmpty);
    expect(host.uploadCalls, 0);
    expect(
      () => staged.first.localUpload!.bytes[0] = 1,
      throwsUnsupportedError,
    );
    expect(
      () => controller.prepareLocalAttachments([file(0)]),
      throwsStateError,
    );
    expect(
      () => controller.prepareLocalAttachments([
        file(maxLocalAttachmentBytes + 1),
      ]),
      throwsStateError,
    );
    expect(
      () => controller.prepareLocalAttachments([
        file(maxInlineTextAttachmentBytes + 1, text: 'too large'),
      ]),
      throwsStateError,
    );
    expect(
      () =>
          controller.prepareLocalAttachments(List.generate(9, (_) => file(1))),
      throwsStateError,
    );
    final full = controller.prepareLocalAttachments([
      file(maxLocalAttachmentBytes),
      file(maxLocalAttachmentBytes),
    ]);
    expect(
      () => controller.prepareLocalAttachments([file(1)], existing: full),
      throwsStateError,
    );
    expect(host.uploadCalls, 0);
    expect(controller.state.attachments, isEmpty);
  });

  test(
    'diagnostic attachments upload gzip bytes without inline text',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _AttachmentHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _FailingTurnAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (_) => agent,
      );
      final logger = _CompressedDiagnosticLogger();
      final controller = AppController(store, connections, agents, logger);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(_firstProfile);
      await controller.ensureActiveAgent();
      controller.openThread(_FailingTurnAgent.thread);
      await _waitUntil(
        () =>
            controller.state.activeThread?.id == _FailingTurnAgent.thread.id &&
            !controller.state.loading,
      );

      await controller.addDebugLogAttachments([
        'session-1800000000000-000000.log.gz',
      ]);
      expect(host.uploadCalls, 0);
      final attachment = controller.state.attachments.single;
      expect(
        attachment.name,
        'agent-diagnostic-session-1800000000000-000000.log.gz',
      );
      expect(attachment.mimeType, 'application/gzip');
      expect(attachment.textContent, isNull);
      expect(attachment.localUpload?.bytes, logger.bytes);
      controller.setComposerDraft('检查压缩日志');
      await controller.sendMessage();
      expect(host.uploadCalls, 1);
      expect(host.uploadedBytes, logger.bytes);
      expect(agent.startedAttachments?.single.textContent, isNull);
      expect(agent.startedAttachments?.single.mimeType, 'application/gzip');
      expect(agent.startedText, '检查压缩日志');
    },
  );

  test(
    'stages attachments locally and reuses uploads after a failed send',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _AttachmentHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _FailingTurnAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(_firstProfile);
      await controller.ensureActiveAgent();

      controller.openThread(_FailingTurnAgent.thread);
      await _waitUntil(
        () =>
            controller.state.activeThread?.id == _FailingTurnAgent.thread.id &&
            !controller.state.loading,
      );

      const attachmentText = 'alpha\nbeta';
      final attachmentBytes = Uint8List.fromList(attachmentText.codeUnits);
      await controller.uploadAttachments([
        LocalAttachmentUpload(
          name: 'notes.txt',
          bytes: attachmentBytes,
          mimeType: 'text/plain',
          textContent: attachmentText,
        ),
      ]);

      expect(host.uploadCalls, 0);
      expect(host.uploadedName, isNull);
      expect(controller.state.attachmentUploading, isFalse);
      expect(controller.state.attachments, hasLength(1));
      final staged = controller.state.attachments.single;
      expect(staged.remotePath, isEmpty);
      expect(staged.id, isNotEmpty);
      expect(staged.localUpload?.bytes, orderedEquals(attachmentBytes));
      // Picker-owned buffers may be reused or changed after returning. The
      // staged payload must retain the exact bytes the user selected.
      attachmentBytes[0] = 0;
      expect(staged.localUpload?.bytes.first, 'a'.codeUnitAt(0));

      const draft = 'Inspect the attachment   ';
      controller.setComposerDraft(draft);
      await controller.sendMessage();

      expect(host.uploadCalls, 1);
      expect(host.uploadedName, 'notes.txt');
      expect(host.uploadedBytes, orderedEquals(attachmentText.codeUnits));
      expect(host.uploadedMaxBytes, maxInlineTextAttachmentBytes);
      expect(agent.startedThreadId, _FailingTurnAgent.thread.id);
      expect(agent.startedText, 'Inspect the attachment');
      expect(agent.startedAttachments, controller.state.attachments);
      expect(
        agent.startedAttachments?.single.remotePath,
        _AttachmentHost.remotePath,
      );
      expect(agent.startedAttachments?.single.textContent, attachmentText);
      expect(agent.startedModel, isNull);
      expect(agent.startedEffort, isNull);
      expect(agent.startedApprovalMode, ApprovalMode.requestApproval);
      expect(agent.startedSandbox, SandboxChoice.workspaceWrite);
      expect(agent.startedCwd, _FailingTurnAgent.thread.cwd);

      expect(controller.state.attachmentUploading, isFalse);
      expect(controller.state.submitting, isFalse);
      expect(controller.state.running, isFalse);
      expect(controller.state.composerDraft, draft);
      expect(controller.state.attachments, hasLength(1));
      expect(controller.state.timeline, _FailingTurnAgent.initialTimeline);
      expect(
        controller.state.timeline.where(
          (entry) => entry.id.startsWith('local-user-'),
        ),
        isEmpty,
      );
      expect(controller.state.error, contains('模型暂时不可用'));

      final draftKey = threadPreferenceKey(
        _firstProfile.id,
        AgentKind.codex,
        _FailingTurnAgent.thread.id,
      );
      await _waitUntil(() => store.value.composerDrafts[draftKey] == draft);
      await controller.sendMessage();
      expect(
        host.uploadCalls,
        1,
        reason: 'retry must reuse a successful upload',
      );
      expect(controller.state.composerDraft, draft);
      expect(controller.state.attachments.single.id, staged.id);
    },
  );

  test(
    'queues active input until explicitly steered without replacing turn',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _AttachmentHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _SteeringAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(_firstProfile);
      await controller.ensureActiveAgent();

      controller.openThread(_SteeringAgent.activeThread);
      await _waitUntil(
        () =>
            controller.state.activeThread?.id ==
                _SteeringAgent.activeThread.id &&
            !controller.state.loading,
      );
      expect(controller.state.running, isTrue);
      expect(controller.state.activeTurnId, 'turn-running');

      controller.setComposerDraft('Continue with tests');
      await controller.sendMessage();

      expect(agent.steeredThreadId, isNull);
      expect(controller.state.queuedMessages, hasLength(1));
      await controller.steerQueuedMessage(
        controller.state.queuedMessages.single.id,
      );

      expect(agent.steeredThreadId, _SteeringAgent.activeThread.id);
      expect(agent.steeredTurnId, 'turn-running');
      expect(agent.steeredText, 'Continue with tests');
      expect(agent.steeredAttachments, isEmpty);
      expect(agent.startedThreadId, isNull);
      expect(controller.state.submitting, isFalse);
      expect(controller.state.running, isTrue);
      expect(controller.state.activeTurnId, 'turn-running');
      expect(controller.state.timeline.last.text, 'Continue with tests');
    },
  );

  test('stops the active turn locally after interrupt succeeds', () async {
    final store = _MemoryProfileStore(
      const StoredProfiles(
        profiles: [_firstProfile],
        selectedProfileId: 'first',
      ),
    );
    final host = _AttachmentHost();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _SteeringAgent();
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(_firstProfile);
    await controller.ensureActiveAgent();

    controller.openThread(_SteeringAgent.activeThread);
    await _waitUntil(
      () =>
          controller.state.activeThread?.id == _SteeringAgent.activeThread.id &&
          !controller.state.loading,
    );

    await controller.stopMessage();

    expect(agent.interruptedThreadId, _SteeringAgent.activeThread.id);
    expect(agent.interruptedTurnId, 'turn-running');
    expect(controller.state.running, isFalse);
    expect(controller.state.activeTurnId, isNull);
    expect(controller.state.activeThread?.status, 'idle');
    expect(controller.state.turnTiming?.stopped, isTrue);
    expect(controller.state.turnTiming?.completedAtMillis, isNotNull);
  });

  test(
    'keeps the local stop when the remote interrupt becomes invalid',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _AttachmentHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _FailingInterruptAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(_firstProfile);
      await controller.ensureActiveAgent();

      controller.openThread(_SteeringAgent.activeThread);
      await _waitUntil(
        () =>
            controller.state.activeThread?.id ==
                _SteeringAgent.activeThread.id &&
            controller.state.running,
      );

      await controller.stopMessage();

      expect(controller.state.running, isFalse);
      expect(controller.state.activeTurnId, isNull);
      expect(controller.state.turnTiming?.stopped, isTrue);
      expect(controller.state.turnTiming?.completedAtMillis, isNotNull);
      expect(controller.state.error, contains('远端停止失败'));
    },
  );

  test(
    'treats an already completed remote turn as a successful stop',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _AttachmentHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _NoActiveInterruptAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(_firstProfile);
      await controller.ensureActiveAgent();

      controller.openThread(_SteeringAgent.activeThread);
      await _waitUntil(
        () =>
            controller.state.activeThread?.id ==
                _SteeringAgent.activeThread.id &&
            controller.state.running,
      );

      await controller.stopMessage();

      expect(controller.state.running, isFalse);
      expect(controller.state.activeTurnId, isNull);
      expect(controller.state.turnTiming?.stopped, isTrue);
      expect(controller.state.error, isNull);
    },
  );

  test('does not restore a spinner from stale in-progress timeline', () async {
    final store = _MemoryProfileStore(
      const StoredProfiles(
        profiles: [_firstProfile],
        selectedProfileId: 'first',
      ),
    );
    final host = _AttachmentHost();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _StaleTimelineAgent();
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(_firstProfile);
    await controller.ensureActiveAgent();

    controller.openThread(_StaleTimelineAgent.settledThread);
    await _waitUntil(
      () =>
          controller.state.activeThread?.id ==
              _StaleTimelineAgent.settledThread.id &&
          !controller.state.loading,
    );

    expect(controller.state.running, isFalse);
    expect(controller.state.activeTurnId, isNull);
  });

  test(
    'shows the workspace picker once after connect and persists the prompt flag',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _WorkspaceHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => _FailingTurnAgent(),
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      await controller.requestConnect(_firstProfile);
      await _waitUntil(() => host.directoryRequests.isNotEmpty);

      expect(host.directoryRequests.single.path, isNull);
      expect(controller.state.workspacePickerVisible, isTrue);
      expect(controller.state.workspaceLoading, isTrue);
      expect(controller.state.profiles.single.workspacePromptShown, isTrue);
      await _waitUntil(() => store.value.profiles.single.workspacePromptShown);
      expect(store.value.profiles.single.workspacePromptShown, isTrue);

      host.directoryRequests.single.result.complete(
        const RemoteDirectoryListing(
          currentPath: '/home/root',
          parentPath: '/home',
        ),
      );
      await _waitUntil(() => !controller.state.workspaceLoading);
      controller.dismissWorkspacePicker();
      await _waitUntil(() => !controller.state.workspacePickerVisible);

      expect(store.value.profiles.single.workspacePromptShown, isTrue);
      await controller.ensureActiveAgent();
      await Future<void>.delayed(Duration.zero);
      expect(host.directoryRequests, hasLength(1));
    },
  );

  test(
    'does not consume the workspace prompt when Agent connect fails',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _WorkspaceHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => _ConnectFailingAgent(),
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      await controller.requestConnect(_firstProfile);
      await controller.ensureActiveAgent();

      expect(controller.state.profiles.single.workspacePromptShown, isFalse);
      expect(store.value.profiles.single.workspacePromptShown, isFalse);
      expect(controller.state.workspacePickerVisible, isFalse);
      expect(host.directoryRequests, isEmpty);
    },
  );

  test(
    'configured workspace consumes the prompt flag without opening',
    () async {
      final profile = _firstProfile.copyWith(workspace: '/srv/project');
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _WorkspaceHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => _FailingTurnAgent(),
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      await controller.requestConnect(profile);
      await controller.ensureActiveAgent();
      await _waitUntil(() => store.value.profiles.single.workspacePromptShown);

      expect(controller.state.workspacePickerVisible, isFalse);
      expect(controller.state.workspaceLoading, isFalse);
      expect(host.directoryRequests, isEmpty);
    },
  );

  test(
    'workspace listing failure consumes the prompt and exposes the error',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(
          profiles: [_firstProfile],
          selectedProfileId: 'first',
        ),
      );
      final host = _WorkspaceHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => _FailingTurnAgent(),
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      await controller.requestConnect(_firstProfile);
      await _waitUntil(() => host.directoryRequests.isNotEmpty);
      host.directoryRequests.single.result.completeError(StateError('目录读取失败'));
      await _waitUntil(() => !controller.state.workspaceLoading);

      expect(controller.state.workspacePickerVisible, isTrue);
      expect(controller.state.workspaceError, contains('目录读取失败'));
      expect(controller.state.profiles.single.workspacePromptShown, isTrue);
      await _waitUntil(() => store.value.profiles.single.workspacePromptShown);
    },
  );

  test('does not roll back a persisted workspace prompt flag', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final connections = ServerConnectionManager();
    final controller = AppController(store, connections);
    addTearDown(() async {
      controller.dispose();
      await connections.close();
    });
    await _waitUntilInitialized(controller);

    final saved = await controller.saveProfile(
      profile.copyWith(name: 'Renamed', workspacePromptShown: false),
    );

    expect(saved.workspacePromptShown, isTrue);
    expect(controller.state.profiles.single.workspacePromptShown, isTrue);
    expect(store.value.profiles.single.workspacePromptShown, isTrue);
  });

  test(
    'consumes the prompt flag without opening when workspace is saved',
    () async {
      final profile = _firstProfile.copyWith(workspace: '/srv/project');
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _WorkspaceHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => _FailingTurnAgent(),
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      await controller.requestConnect(profile);
      await controller.ensureActiveAgent();
      await _waitUntil(() => store.value.profiles.single.workspacePromptShown);

      expect(controller.state.workspacePickerVisible, isFalse);
      expect(controller.state.profiles.single.workspacePromptShown, isTrue);
      expect(host.directoryRequests, isEmpty);
    },
  );

  test('only applies the latest workspace browse result', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _WorkspaceHost();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => _FailingTurnAgent(),
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();

    final firstBrowse = controller.browseWorkspace('/srv/first');
    await _waitUntil(() => host.directoryRequests.length == 1);
    final secondBrowse = controller.browseWorkspace('/srv/second');
    await _waitUntil(() => host.directoryRequests.length == 2);
    host.directoryRequests[1].result.complete(
      const RemoteDirectoryListing(
        currentPath: '/srv/second',
        directories: <RemoteDirectory>[
          RemoteDirectory(name: 'latest', path: '/srv/second/latest'),
        ],
      ),
    );
    await secondBrowse;
    host.directoryRequests[0].result.complete(
      const RemoteDirectoryListing(
        currentPath: '/srv/first',
        directories: <RemoteDirectory>[
          RemoteDirectory(name: 'stale', path: '/srv/first/stale'),
        ],
      ),
    );
    await firstBrowse;

    expect(controller.state.workspaceCurrentPath, '/srv/second');
    expect(controller.state.workspaceDirectories.single.name, 'latest');
  });

  test('drops a workspace listing after switching profiles', () async {
    final first = _firstProfile.copyWith(workspacePromptShown: true);
    final second = _secondProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [first, second], selectedProfileId: first.id),
    );
    final firstHost = _WorkspaceHost();
    final secondHost = _WorkspaceHost();
    final hosts = <_WorkspaceHost>[firstHost, secondHost];
    var hostIndex = 0;
    final connections = ServerConnectionManager(
      clientFactory: () => hosts[hostIndex++],
    );
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => _FailingTurnAgent(),
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(first);
    await controller.ensureActiveAgent();

    final pendingBrowse = controller.browseWorkspace('/stale-request');
    await _waitUntil(() => firstHost.directoryRequests.isNotEmpty);
    controller.selectProfile(second.id);
    await _waitUntil(() => controller.state.selectedProfileId == second.id);

    firstHost.directoryRequests.single.result.complete(
      const RemoteDirectoryListing(
        currentPath: '/stale-result',
        directories: <RemoteDirectory>[
          RemoteDirectory(name: 'old', path: '/stale-result/old'),
        ],
      ),
    );
    await pendingBrowse;

    expect(controller.state.selectedProfileId, second.id);
    expect(controller.state.workspacePickerVisible, isFalse);
    expect(controller.state.workspaceCurrentPath, isNot('/stale-result'));
    expect(controller.state.workspaceDirectories, isEmpty);
  });

  test('drops a workspace listing after dismissing the picker', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _WorkspaceHost();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => _FailingTurnAgent(),
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();

    final pendingBrowse = controller.browseWorkspace(null);
    await _waitUntil(() => host.directoryRequests.isNotEmpty);
    expect(host.directoryRequests.single.path, isNull);
    expect(controller.state.workspacePickerVisible, isTrue);

    controller.dismissWorkspacePicker();
    expect(controller.state.workspacePickerVisible, isFalse);
    expect(controller.state.workspaceLoading, isFalse);
    host.directoryRequests.single.result.complete(
      const RemoteDirectoryListing(
        currentPath: '/late-result',
        directories: <RemoteDirectory>[
          RemoteDirectory(name: 'late', path: '/late-result/late'),
        ],
      ),
    );
    await pendingBrowse;

    expect(controller.state.workspacePickerVisible, isFalse);
    expect(controller.state.workspaceCurrentPath, isNot('/late-result'));
    expect(controller.state.workspaceDirectories, isEmpty);
  });

  test('only applies the latest workspace browse result', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _WorkspaceHost();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => _FailingTurnAgent(),
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();

    final firstBrowse = controller.browseWorkspace('/first');
    await _waitUntil(() => host.directoryRequests.length == 1);
    final secondBrowse = controller.browseWorkspace('/second');
    await _waitUntil(() => host.directoryRequests.length == 2);
    host.directoryRequests[1].result.complete(
      const RemoteDirectoryListing(currentPath: '/second-result'),
    );
    await secondBrowse;
    host.directoryRequests[0].result.complete(
      const RemoteDirectoryListing(currentPath: '/stale-first-result'),
    );
    await firstBrowse;

    expect(controller.state.workspaceCurrentPath, '/second-result');
    expect(controller.state.workspaceLoading, isFalse);
  });

  test('does not confirm a workspace while its listing is loading', () async {
    final store = _MemoryProfileStore(
      const StoredProfiles(
        profiles: [_firstProfile],
        selectedProfileId: 'first',
      ),
    );
    final host = _WorkspaceHost();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => _FailingTurnAgent(),
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);

    await controller.requestConnect(_firstProfile);
    await _waitUntil(() => host.directoryRequests.isNotEmpty);
    await controller.confirmWorkspace();

    expect(controller.state.workspacePickerVisible, isTrue);
    expect(controller.state.workspaceLoading, isTrue);
    expect(store.value.profiles.single.workspace, isEmpty);
    host.directoryRequests.single.result.complete(
      const RemoteDirectoryListing(currentPath: '/home/root'),
    );
    await _waitUntil(() => !controller.state.workspaceLoading);
  });

  test('confirms the listed workspace and closes the picker', () async {
    final profile = _firstProfile.copyWith(
      workspace: '/srv/original',
      workspacePromptShown: true,
    );
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _WorkspaceHost();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => _FailingTurnAgent(),
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();

    final pendingPicker = controller.showWorkspacePicker();
    await _waitUntil(() => host.directoryRequests.isNotEmpty);
    expect(host.directoryRequests.single.path, '/srv/original');
    host.directoryRequests.single.result.complete(
      const RemoteDirectoryListing(
        currentPath: '/srv/project',
        parentPath: '/srv',
        directories: <RemoteDirectory>[
          RemoteDirectory(name: 'lib', path: '/srv/project/lib'),
        ],
      ),
    );
    await pendingPicker;

    expect(controller.state.workspaceCurrentPath, '/srv/project');
    expect(controller.state.workspaceDirectories.single.name, 'lib');
    controller.confirmWorkspace();
    await _waitUntil(
      () => store.value.profiles.single.workspace == '/srv/project',
    );

    expect(controller.state.workspacePickerVisible, isFalse);
    expect(controller.state.profiles.single.workspace, '/srv/project');
    expect(store.value.profiles.single.workspacePromptShown, isTrue);
  });

  test(
    'failed agent can recover by selecting the SSH home workspace',
    () async {
      final profile = _firstProfile.copyWith(
        workspace: '/removed',
        workspacePromptShown: true,
      );
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _WorkspaceHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (_) => _RequiresValidWorkspaceAgent(),
      );
      final key = AgentConnectionKey(
        profileId: profile.id,
        agent: AgentKind.codex,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      await controller.ensureActiveAgent();
      expect(agents.states[key]?.phase, ConnectionPhase.failed);
      final open = controller.showWorkspacePicker();
      await _waitUntil(() => host.directoryRequests.isNotEmpty);
      expect(host.directoryRequests.single.path, '/removed');
      host.directoryRequests.single.result.completeError(
        SftpStatusError(SftpStatusCode.noSuchFile, 'No such file'),
      );
      await _waitUntil(() => host.directoryRequests.length == 2);
      expect(host.directoryRequests.last.path, isNull);
      host.directoryRequests.last.result.complete(
        const RemoteDirectoryListing(currentPath: '/users/fixture'),
      );
      await open;
      expect(controller.state.workspaceCurrentPath, '/users/fixture');
      expect(controller.state.workspaceError, isNull);
      expect(store.value.profiles.single.workspace, '/removed');
      await controller.confirmWorkspace();
      expect(store.value.profiles.single.workspace, '/users/fixture');
      expect(agents.states[key]?.phase, ConnectionPhase.connected);
    },
  );

  test(
    'opens and browses the SFTP file manager for the connected profile',
    () async {
      final profile = _firstProfile.copyWith(
        workspace: '/srv/project',
        workspacePromptShown: true,
      );
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FileManagerHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final controller = AppController(store, connections);
      addTearDown(() async {
        controller.dispose();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);

      controller.showFileManager();
      await _waitUntil(() => host.listRequests.isNotEmpty);
      expect(controller.state.screen, AppScreen.fileManager);
      expect(host.listRequests.single.path, '/srv/project');
      host.listRequests.single.result.complete(
        const RemoteFileListing(
          currentPath: '/srv/project',
          parentPath: '/srv',
          entries: <RemoteFileEntry>[
            RemoteFileEntry(
              name: 'lib',
              path: '/srv/project/lib',
              kind: RemoteFileKind.directory,
            ),
          ],
        ),
      );
      await _waitUntil(() => !controller.state.fileManagerLoading);

      expect(controller.state.fileManagerCurrentPath, '/srv/project');
      expect(controller.state.fileManagerEntries.single.name, 'lib');
      controller.closeFileManager();
      expect(controller.state.screen, AppScreen.threads);
      expect(controller.state.fileManagerProfileId, isNull);
      expect(controller.state.fileManagerEntries, isEmpty);
    },
  );

  test(
    'file manager falls back to SSH home only for a missing initial directory',
    () async {
      final profile = _firstProfile.copyWith(
        workspace: '/removed',
        workspacePromptShown: true,
      );
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FileManagerHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final controller = AppController(store, connections);
      addTearDown(() async {
        controller.dispose();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      controller.showFileManager();
      await _waitUntil(() => host.listRequests.isNotEmpty);
      expect(host.listRequests.single.path, '/removed');
      host.listRequests.single.result.completeError(
        RemoteDirectoryUnavailable('不是目录'),
      );
      await _waitUntil(() => host.listRequests.length == 2);
      expect(host.listRequests.last.path, isNull);
      host.listRequests.last.result.complete(
        const RemoteFileListing(currentPath: '/users/fixture'),
      );
      await _waitUntil(() => !controller.state.fileManagerLoading);
      expect(controller.state.fileManagerCurrentPath, '/users/fixture');
      expect(controller.state.fileManagerError, isNull);
      expect(store.value.profiles.single.workspace, '/removed');

      controller.browseFileManager('/vanished-child');
      await _waitUntil(() => host.listRequests.length == 3);
      host.listRequests.last.result.completeError(
        SftpStatusError(SftpStatusCode.noSuchFile, 'No such file'),
      );
      await _waitUntil(() => !controller.state.fileManagerLoading);
      expect(controller.state.fileManagerError, contains('No such file'));
      expect(controller.state.fileManagerCurrentPath, '/users/fixture');
      controller.closeFileManager();
      controller.showFileManager();
      await _waitUntil(() => host.listRequests.length == 4);
      host.listRequests.last.result.completeError(
        SftpStatusError(SftpStatusCode.permissionDenied, 'Permission denied'),
      );
      await _waitUntil(() => !controller.state.fileManagerLoading);
      expect(controller.state.fileManagerError, contains('Permission denied'));
      expect(host.listRequests.length, 4);
    },
  );

  test('drops a late file-manager listing after the page closes', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _FileManagerHost();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final controller = AppController(store, connections);
    addTearDown(() async {
      controller.dispose();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);

    controller.showFileManager();
    await _waitUntil(() => host.listRequests.isNotEmpty);
    controller.closeFileManager();
    host.listRequests.single.result.complete(
      const RemoteFileListing(
        currentPath: '/stale',
        entries: <RemoteFileEntry>[
          RemoteFileEntry(
            name: 'stale.txt',
            path: '/stale/stale.txt',
            kind: RemoteFileKind.file,
          ),
        ],
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(controller.state.screen, AppScreen.threads);
    expect(controller.state.fileManagerEntries, isEmpty);
    expect(controller.state.fileManagerCurrentPath, isEmpty);
  });

  test(
    'creates a folder and refreshes the current file-manager directory',
    () async {
      final profile = _firstProfile.copyWith(
        workspace: '/srv',
        workspacePromptShown: true,
      );
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FileManagerHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final controller = AppController(store, connections);
      addTearDown(() async {
        controller.dispose();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      controller.showFileManager();
      await _waitUntil(() => host.listRequests.length == 1);
      host.listRequests[0].result.complete(
        const RemoteFileListing(currentPath: '/srv', parentPath: '/'),
      );
      await _waitUntil(() => !controller.state.fileManagerLoading);

      final create = controller.createRemoteDirectory('reports');
      await _waitUntil(() => host.listRequests.length == 2);
      expect(host.createdDirectory, '/srv');
      expect(host.createdName, 'reports');
      expect(controller.state.fileManagerOperation, '正在新建文件夹');
      host.listRequests[1].result.complete(
        const RemoteFileListing(
          currentPath: '/srv',
          parentPath: '/',
          entries: <RemoteFileEntry>[
            RemoteFileEntry(
              name: 'reports',
              path: '/srv/reports',
              kind: RemoteFileKind.directory,
            ),
          ],
        ),
      );
      await create;

      expect(controller.state.fileManagerOperation, isNull);
      expect(controller.state.fileManagerEntries.single.name, 'reports');
      expect(controller.state.diagnostic, '已新建文件夹');
    },
  );

  test(
    'uploads, copies, moves and downloads through file-manager state',
    () async {
      final profile = _firstProfile.copyWith(
        workspace: '/srv',
        workspacePromptShown: true,
      );
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FileManagerHost();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final controller = AppController(store, connections);
      addTearDown(() async {
        controller.dispose();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      controller.showFileManager();
      await _waitUntil(() => host.listRequests.length == 1);
      const file = RemoteFileEntry(
        name: 'notes.txt',
        path: '/srv/notes.txt',
        kind: RemoteFileKind.file,
        sizeBytes: 3,
      );
      const listing = RemoteFileListing(
        currentPath: '/srv',
        parentPath: '/',
        entries: <RemoteFileEntry>[file],
      );
      host.listRequests[0].result.complete(listing);
      await _waitUntil(() => !controller.state.fileManagerLoading);

      final upload = controller.uploadRemoteFiles(<LocalRemoteFileUpload>[
        LocalRemoteFileUpload(
          name: 'upload.txt',
          sizeBytes: 3,
          chunks: Stream<List<int>>.value(const <int>[1, 2, 3]),
        ),
      ]);
      await _waitUntil(() => host.listRequests.length == 2);
      host.listRequests[1].result.complete(listing);
      await upload;
      expect(host.uploadedDirectory, '/srv');
      expect(host.uploadedName, 'upload.txt');
      expect(host.uploadedBytes, <int>[1, 2, 3]);
      expect(controller.state.diagnostic, '已上传 1 个文件');

      controller.cutRemoteFiles(const <RemoteFileEntry>[file]);
      expect(
        controller.state.fileManagerClipboard?.mode,
        RemoteFileTransferMode.move,
      );
      final paste = controller.pasteRemoteFiles();
      await _waitUntil(() => host.listRequests.length == 3);
      host.listRequests[2].result.complete(listing);
      await paste;
      expect(host.transferredPaths, <String>['/srv/notes.txt']);
      expect(host.transferDestination, '/srv');
      expect(host.transferMode, RemoteFileTransferMode.move);
      expect(controller.state.fileManagerClipboard, isNull);

      host.downloadChunks = <Uint8List>[
        Uint8List.fromList(const <int>[7, 8]),
        Uint8List.fromList(const <int>[9]),
      ];
      final received = <int>[];
      final download = controller.downloadFileManagerFile(
        file.path,
        writeChunk: (chunk) async => received.addAll(chunk),
      );
      await _waitUntil(() => host.listRequests.length == 4);
      host.listRequests[3].result.complete(listing);
      await download;
      expect(received, <int>[7, 8, 9]);
      expect(controller.state.diagnostic, '已保存到本地');
    },
  );

  test('reads global settings including the real server API key', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _FingerprintClient();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _SettingsAgent();
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();

    await controller.showAgentSettings();

    expect(agent.readCalls, 1);
    expect(controller.state.agentSettingsVisible, isTrue);
    expect(controller.state.agentSettingsLoading, isFalse);
    expect(controller.state.agentSettings?.apiKey, 'sk-server-value');
    expect(controller.state.agentSettings?.modelProvider, 'custom-provider');
  });

  test('fetches API models with the connected server settings', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _FingerprintClient();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _SettingsAgent()
      ..apiModelList = const <ApiModelOption>[
        ApiModelOption(modelId: 'gpt-api-model', contextWindowTokens: 128000),
      ];
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();

    await controller.fetchApiModelOptions();

    expect(agent.readCalls, 1);
    expect(agent.fetchApiModelsCalls, 1);
    expect(agent.fetchedBaseUrl, agent.readValue.baseUrl);
    expect(agent.fetchedApiKey, 'sk-server-value');
    expect(agent.fetchedProxyUrl, 'http://127.0.0.1:7890');
    expect(controller.state.apiModelOptions.single.modelId, 'gpt-api-model');
    expect(controller.state.apiModelOptionsLoading, isFalse);
    expect(controller.state.apiModelOptionsError, isNull);
  });

  test('fetches API models with unsaved settings drafts', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _FingerprintClient();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _SettingsAgent();
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();

    final models = await controller.fetchApiModelOptions(
      baseUrl: 'https://draft.example/v1',
      apiKey: 'sk-draft',
      proxyUrl: 'http://draft-proxy:7890',
    );

    expect(models.single.modelId, 'gpt-api-model');
    expect(agent.readCalls, 0);
    expect(agent.fetchedBaseUrl, 'https://draft.example/v1');
    expect(agent.fetchedApiKey, 'sk-draft');
    expect(agent.fetchedProxyUrl, 'http://draft-proxy:7890');
  });

  test('persists custom models and rebuilds the visible catalog', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _FingerprintClient();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _SettingsAgent()
      ..modelList = const <AgentModel>[
        AgentModel(id: 'remote-a', model: 'remote-a', displayName: 'Remote A'),
        AgentModel(id: 'remote-b', model: 'remote-b', displayName: 'Remote B'),
      ];
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();
    await _waitUntil(() => controller.state.models.length == 2);

    controller.saveCustomModel(
      null,
      const CustomModelDefinition(
        modelId: 'remote-a',
        displayName: 'Custom A',
        contextWindowTokens: 200000,
        maxOutputTokens: 32000,
        apiProtocol: ModelApiProtocol.responses,
      ),
    );
    await _waitUntil(
      () => store.value.profiles.single
          .modelSettings(AgentKind.codex)
          .customModels
          .isNotEmpty,
    );

    final custom = controller.state.models.firstWhere(
      (model) => model.model == 'remote-a',
    );
    expect(custom.isCustom, isTrue);
    expect(custom.displayName, 'Custom A');
    expect(custom.contextWindowTokens, 200000);
    expect(custom.apiProtocol, ModelApiProtocol.responses);

    controller.setModelHidden('remote-b', true);
    await _waitUntil(
      () => store.value.profiles.single
          .modelSettings(AgentKind.codex)
          .hiddenModelIds
          .contains('remote-b'),
    );
    expect(
      controller.state.models.any((model) => model.model == 'remote-b'),
      isFalse,
    );

    controller.setModelHidden('remote-b', false);
    await _waitUntil(
      () => !store.value.profiles.single
          .modelSettings(AgentKind.codex)
          .hiddenModelIds
          .contains('remote-b'),
    );
    expect(
      controller.state.models.any((model) => model.model == 'remote-b'),
      isTrue,
    );

    controller.deleteCustomModel('remote-a');
    await _waitUntil(
      () => store.value.profiles.single
          .modelSettings(AgentKind.codex)
          .customModels
          .isEmpty,
    );
    final settings = store.value.profiles.single.modelSettings(AgentKind.codex);
    expect(settings.managedModelIds, isNot(contains('remote-a')));
    expect(
      controller.state.models.any((model) => model.model == 'remote-a'),
      isTrue,
    );
    final restored = controller.state.models.firstWhere(
      (model) => model.model == 'remote-a',
    );
    expect(restored.isCustom, isFalse);
    expect(restored.displayName, 'Remote A');
  });

  test(
    'ignores stale Codex removal tombstones from older app versions',
    () async {
      final profile = _firstProfile.copyWith(
        workspacePromptShown: true,
        agentModelSettings: const <AgentKind, AgentModelSettings>{
          AgentKind.codex: AgentModelSettings(
            managedModelIds: <String>['gpt-6-astra'],
          ),
        },
      );
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final connections = ServerConnectionManager(
        clientFactory: _FingerprintClient.new,
      );
      final agent = _SettingsAgent()
        ..modelList = const <AgentModel>[
          AgentModel(
            id: 'gpt-6-astra',
            model: 'gpt-6-astra',
            displayName: 'GPT-6-Astra',
            defaultEffort: 'medium',
            efforts: <String>['low', 'medium', 'high', 'xhigh', 'max', 'ultra'],
          ),
        ];
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });

      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      await controller.ensureActiveAgent();
      await _waitUntil(() => controller.state.models.isNotEmpty);

      expect(controller.state.models.single.model, 'gpt-6-astra');
      expect(controller.state.models.single.efforts, <String>[
        'low',
        'medium',
        'high',
        'xhigh',
        'max',
        'ultra',
      ]);
    },
  );

  test('tests global settings without saving or disconnecting', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _FingerprintClient();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _SettingsAgent();
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final diagnostics = _RecordingDiagnosticLogger();
    final controller = AppController(store, connections, agents, diagnostics);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();
    await controller.showAgentSettings();

    await controller.testAgentSettings(
      baseUrl: 'https://candidate.example/v1',
      apiKey: 'sk-candidate',
      proxyUrl: 'http://proxy.example:7890',
      testModel: 'gpt-candidate',
    );

    expect(agent.testCalls, 1);
    expect(agent.testedBaseUrl, 'https://candidate.example/v1');
    expect(agent.testedApiKey, 'sk-candidate');
    expect(agent.testedProxyUrl, 'http://proxy.example:7890');
    expect(agent.testedModel, 'gpt-candidate');
    expect(controller.state.agentSettingsTestResult?.successful, isTrue);
    expect(
      diagnostics.records,
      contains(
        contains(
          'INFO AgentSettings test_requested profile=${profile.id} '
          'agent=codex baseUrl=configured apiKey=configured '
          'proxy=configured model=configured',
        ),
      ),
    );
    expect(
      diagnostics.records,
      contains(
        contains(
          'INFO AgentSettings test_completed profile=${profile.id} '
          'agent=codex successful=true reason=success',
        ),
      ),
    );
    expect(diagnostics.records.join('\n'), isNot(contains('sk-candidate')));
    expect(controller.state.agentSettingsVisible, isTrue);
    expect(host.connected, isTrue);
    expect(agent.connected, isTrue);
    expect(
      store.value.profiles.single.modelSettings(AgentKind.codex).testModel,
      isEmpty,
    );
  });

  test('preserves threads when settings restart the Agent', () async {
    final profile = localLinuxProfile(
      _localLinuxInstance,
    ).copyWith(hostFingerprint: 'SHA256:local', workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _FingerprintClient();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _SettingsAgent()
      ..listedThreads = <AgentThread>[
        _FailingTurnAgent.thread.copyWith(modelProvider: 'custom-provider'),
        const AgentThread(
          id: 'older-thread',
          title: 'Older conversation',
          modelProvider: 'custom-provider',
        ),
      ];
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final diagnostics = _RecordingDiagnosticLogger();
    final runtime = _FakeLocalLinuxRuntime();
    final controller = AppController(
      store,
      connections,
      agents,
      diagnostics,
      null,
      null,
      runtime,
    );
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();
    expect(
      controller.state.threads.map((thread) => thread.id),
      containsAll(<String>['attachment-thread', 'older-thread']),
    );
    await controller.showAgentSettings();

    // A reconnect may return only the newest page while older pages were
    // already visible before the settings save.
    agent.listedThreads = <AgentThread>[
      _FailingTurnAgent.thread.copyWith(
        title: 'Newest after settings save',
        modelProvider: 'custom-provider',
      ),
    ];

    await controller.saveAgentSettings(
      baseUrl: 'https://models.example/v1',
      apiKey: '',
      proxyUrl: 'http://127.0.0.1:7890',
      defaultModel: '  gpt-saved  ',
      defaultSubagentModel: '',
      defaultReasoningEffort: 'HIGH',
      testModel: '  gpt-test-saved  ',
      websocketPolicy: 'auto',
      preserveCurrentProvider: true,
      contextLimit: 0,
    );

    expect(agent.writeCalls, 1);
    expect(agent.writtenApiKey, isEmpty);
    expect(agent.writtenDefaultModel, 'gpt-saved');
    expect(agent.writtenDefaultEffort, 'high');
    expect(agent.writtenPreserveProvider, isTrue);
    final saved = store.value.profiles.single.modelSettings(AgentKind.codex);
    expect(saved.preferredModel, 'gpt-saved');
    expect(saved.preferredEffort, 'high');
    expect(saved.testModel, 'gpt-test-saved');
    expect(controller.state.agentSettingsVisible, isFalse);
    expect(controller.state.screen, AppScreen.threads);
    expect(
      controller.state.threads.map((thread) => thread.id),
      containsAll(<String>['attachment-thread', 'older-thread']),
    );
    expect(controller.state.threads.first.title, 'Newest after settings save');

    // A Codex URL update must keep the configured Provider even if an older UI
    // caller sends preserveCurrentProvider=false.
    await controller.showAgentSettings();
    agent.listedThreads = const <AgentThread>[
      AgentThread(id: 'new-relay-thread', modelProvider: 'custom-provider'),
    ];
    await controller.saveAgentSettings(
      baseUrl: 'https://models-new.example/v1',
      apiKey: '',
      proxyUrl: '',
      defaultModel: 'gpt-relay-new',
      defaultSubagentModel: '',
      defaultReasoningEffort: 'high',
      testModel: 'gpt-relay-new',
      websocketPolicy: 'auto',
      preserveCurrentProvider: false,
      contextLimit: 0,
    );
    expect(agent.writtenPreserveProvider, isTrue);
    expect(
      controller.state.threads.map((thread) => thread.id),
      containsAll(<String>[
        'attachment-thread',
        'older-thread',
        'new-relay-thread',
      ]),
    );
    expect(host.connected, isTrue);
    expect(agent.connected, isTrue);
    expect(agent.disconnectCount, 2);
    expect(agent.connectCount, 3);
    expect(runtime.stopCalls, 0);
    expect(
      diagnostics.records,
      contains(
        contains(
          'INFO AgentSettings save_completed profile=${profile.id} '
          'agent=codex restart=success',
        ),
      ),
    );
    final diagnosticText = diagnostics.records.join('\n');
    expect(diagnosticText, isNot(contains('https://models.example/v1')));
    expect(diagnosticText, isNot(contains('http://127.0.0.1:7890')));
    expect(diagnosticText, isNot(contains('gpt-saved')));
  });

  test('recovers the retained Agent when its settings restart fails', () async {
    final profile = localLinuxProfile(
      _localLinuxInstance,
    ).copyWith(hostFingerprint: 'SHA256:local', workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _FingerprintClient();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _SettingsAgent()..failConnectAttempt = 2;
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final diagnostics = _RecordingDiagnosticLogger();
    final runtime = _FakeLocalLinuxRuntime();
    final controller = AppController(
      store,
      connections,
      agents,
      diagnostics,
      const <Duration>[Duration.zero],
      null,
      runtime,
    );
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();
    await controller.showAgentSettings();

    await controller.saveAgentSettings(
      baseUrl: 'https://models.example/v1',
      apiKey: '',
      proxyUrl: '',
      defaultModel: 'gpt-saved',
      defaultSubagentModel: '',
      defaultReasoningEffort: 'high',
      testModel: 'gpt-test-saved',
      websocketPolicy: 'auto',
      preserveCurrentProvider: true,
      contextLimit: 0,
    );
    await _waitUntil(
      () =>
          agent.connectCount == 3 &&
          controller
                  .state
                  .agentConnectionStates[AgentConnectionKey(
                    profileId: profile.id,
                    agent: AgentKind.codex,
                  )]
                  ?.phase ==
              ConnectionPhase.connected,
    );

    expect(host.connected, isTrue);
    expect(agent.connected, isTrue);
    expect(runtime.stopCalls, 0);
    expect(controller.state.error, contains('配置已保存，但重新连接失败'));
    expect(controller.backgroundConnectionIntent.hostProfileIds, [profile.id]);
    expect(controller.backgroundConnectionIntent.agentConnectionKeys, [
      '${profile.id}\u0000codex',
    ]);
    expect(
      diagnostics.records,
      contains(
        contains(
          'WARN AgentSettings save_restart_failed profile=${profile.id} '
          'agent=codex error=StateError',
        ),
      ),
    );
  });

  test('drops a global settings read after the dialog is dismissed', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final store = _MemoryProfileStore(
      StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
    );
    final host = _FingerprintClient();
    final connections = ServerConnectionManager(clientFactory: () => host);
    final agent = _SettingsAgent()
      ..readCompleter = Completer<AgentGlobalSettings>();
    final agents = AgentConnectionManager(
      connections,
      clientFactory: (kind) => agent,
    );
    final controller = AppController(store, connections, agents);
    addTearDown(() async {
      controller.dispose();
      await agents.close();
      await connections.close();
    });
    await _waitUntilInitialized(controller);
    await controller.requestConnect(profile);
    await controller.ensureActiveAgent();

    final pending = controller.showAgentSettings();
    await _waitUntil(() => controller.state.agentSettingsLoading);
    controller.dismissAgentSettings();
    agent.readCompleter!.complete(agent.readValue);
    await pending;

    expect(controller.state.agentSettingsVisible, isFalse);
    expect(controller.state.agentSettings, isNull);
    expect(controller.state.agentSettingsError, isNull);
  });

  group('version query network', () {
    const agent = AgentKind.codex;
    const savedProxy = 'https://proxy.example:8080';
    final profile = _firstProfile.copyWith(proxyUrl: savedProxy);
    late _MemoryProfileStore store;
    late ServerConnectionManager connections;
    late _VersionHost host;
    late _ControlledCodexCatalog device;
    late AppController controller;

    setUp(() async {
      store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile, _secondProfile]),
      );
      host = _VersionHost();
      connections = ServerConnectionManager(
        profiledClientFactory: (p) =>
            p.id == profile.id ? host : _VersionHost(),
      );
      device = _ControlledCodexCatalog();
      controller = AppController(
        store,
        connections,
        null,
        null,
        null,
        null,
        null,
        device,
      );
      await _waitUntilInitialized(controller);
      await connections.connect(profile);
    });

    tearDown(() async {
      controller.dispose();
      await connections.close();
    });

    test(
      'defaults to SSH direct and only uses a proxy when selected',
      () async {
        final direct = controller.refreshCodexVersions(profile.id);
        expect(host.requests.single.script, isNot(contains(savedProxy)));
        host.requests.single.response.complete('AGENT_VERSIONS=["0.175.0"]');
        await direct;
        expect(controller.state.codexVersions.first, '0.175.0');

        final proxy = controller.refreshAgentVersions(
          profile.id,
          agent,
          network: VersionNetwork.serverProxy,
        );
        expect(host.requests.last.script, contains(savedProxy));
        host.requests.last.response.complete('AGENT_VERSIONS=PROXY');
        await proxy;
        expect(controller.state.codexVersionsError, contains('代理'));
        expect(controller.state.codexVersions.first, '0.175.0');
        expect(device.calls, 0);

        const temporary = 'http://temp.example:8080';
        final retry = controller.refreshAgentVersions(
          profile.id,
          agent,
          network: VersionNetwork.serverProxy,
          proxyUrl: temporary,
        );
        expect(host.requests.last.script, contains(temporary));
        expect(host.requests.last.script, isNot(contains(savedProxy)));
        host.requests.last.response.complete('AGENT_VERSIONS=["0.176.0"]');
        await retry;
        expect(controller.state.codexVersions.first, '0.176.0');
        expect(controller.state.codexVersionsError, isNull);
        expect(store.writes, isEmpty);
        expect(controller.state.profiles.first, profile);
        expect(host.connectCount, 1);
      },
    );

    test(
      'switching to phone wins over a late SSH response and localizes timeouts',
      () async {
        final old = controller.refreshCodexVersions(profile.id);
        final direct = controller.refreshAgentVersions(
          profile.id,
          agent,
          network: VersionNetwork.device,
        );
        expect(device.calls, 1);
        device.response.completeError(
          TimeoutException('Future not completed', const Duration(seconds: 15)),
        );
        await direct;
        host.requests.single.response.complete('AGENT_VERSIONS=["0.200.0"]');
        await old;
        expect(controller.state.codexVersions, isEmpty);
        expect(controller.state.codexVersionsLoading, isFalse);
        expect(controller.state.codexVersionsError, contains('超时'));
        expect(controller.state.codexVersionsError, isNot(contains('Future')));
      },
    );

    test(
      'a dismissed dialog, another profile and an old SSH lease cannot publish stale results',
      () async {
        final closed = controller.refreshCodexVersions(profile.id);
        controller.cancelVersionRefresh(profile.id, agent);
        host.requests.single.response.complete('AGENT_VERSIONS=["0.300.0"]');
        await closed;
        expect(controller.state.codexVersions, isEmpty);
        expect(controller.state.codexVersionsLoading, isFalse);

        final stale = controller.refreshCodexVersions(profile.id);
        await connections.disconnect(profile.id);
        await connections.connect(profile);
        host.requests.last.response.complete('AGENT_VERSIONS=["0.200.0"]');
        await stale;
        expect(controller.state.codexVersions, isEmpty);
        expect(controller.state.codexVersionsError, contains('连接已变化'));
        expect(
          controller.versionCatalogFor(_secondProfile.id, agent).error,
          isNull,
        );

        final pending = controller.refreshCodexVersions(profile.id);
        await controller.refreshAgentVersions(
          _secondProfile.id,
          agent,
          network: VersionNetwork.serverProxy,
          proxyUrl: savedProxy,
        );
        host.requests.last.response.complete('AGENT_VERSIONS=["0.199.0"]');
        await pending;
        expect(controller.state.codexVersions, isEmpty);
        expect(controller.state.codexVersionsError, contains('SSH'));
        expect(controller.versionCatalogFor(profile.id, agent).error, isNull);
        expect(device.calls, 0);
      },
    );
  });

  test(
    'Agent version catalogs keep lists, loading and errors independent',
    () async {
      final store = _MemoryProfileStore(
        const StoredProfiles(profiles: [_firstProfile]),
      );
      final connections = ServerConnectionManager();
      final codex = _ControlledCodexCatalog();
      final openCode = _ControlledOpenCodeCatalog();
      final claudeCode = _ControlledClaudeCodeCatalog();
      final controller = AppController(
        store,
        connections,
        null,
        null,
        null,
        null,
        null,
        codex,
        null,
        openCode,
        claudeCode,
      );
      addTearDown(() async {
        controller.dispose();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      final codexRefresh = controller.refreshCodexVersions(_firstProfile.id);
      final openCodeRefresh = controller.refreshOpenCodeVersions(
        _firstProfile.id,
      );
      final claudeRefresh = controller.refreshClaudeCodeVersions(
        _firstProfile.id,
      );
      expect(controller.state.codexVersionsLoading, isTrue);
      expect(controller.state.openCodeVersionsLoading, isTrue);
      expect(controller.state.claudeCodeVersionsLoading, isTrue);

      claudeCode.response.complete(['2.1.293', '2.1.292']);
      await claudeRefresh;
      expect(controller.state.claudeCodeVersions, ['2.1.293', '2.1.292']);
      expect(controller.state.claudeCodeVersionsLoading, isFalse);
      expect(controller.state.codexVersionsLoading, isTrue);
      expect(controller.state.openCodeVersionsLoading, isTrue);

      openCode.response.completeError(
        StateError('OpenCode registry unavailable'),
      );
      await openCodeRefresh;
      expect(
        controller.state.openCodeVersionsError,
        contains('registry unavailable'),
      );
      expect(controller.state.openCodeVersionsLoading, isFalse);
      expect(controller.state.claudeCodeVersionsError, isNull);
      expect(controller.state.codexVersionsError, isNull);

      codex.response.complete(['0.162.1', '0.162.0']);
      await codexRefresh;
      expect(controller.state.codexVersions, ['0.162.1', '0.162.0']);
      expect(controller.state.openCodeVersions, isEmpty);
      expect(controller.state.claudeCodeVersions, ['2.1.293', '2.1.292']);

      openCode.response = Completer<List<String>>();
      final retry = controller.refreshOpenCodeVersions(_firstProfile.id);
      expect(controller.state.openCodeVersionsError, isNull);
      expect(controller.state.openCodeVersionsLoading, isTrue);
      openCode.response.complete(['1.18.11', '1.18.10']);
      await retry;
      expect(controller.state.openCodeVersions, ['1.18.11', '1.18.10']);
      expect(controller.state.codexVersions, ['0.162.1', '0.162.0']);
      expect(controller.state.claudeCodeVersions, ['2.1.293', '2.1.292']);
    },
  );

  test(
    'unsaved server drafts can refresh every Agent version catalog',
    () async {
      final store = _MemoryProfileStore(const StoredProfiles());
      final connections = ServerConnectionManager();
      final codex = _ControlledCodexCatalog();
      final openCode = _ControlledOpenCodeCatalog();
      final claudeCode = _ControlledClaudeCodeCatalog();
      final controller = AppController(
        store,
        connections,
        null,
        null,
        null,
        null,
        null,
        codex,
        null,
        openCode,
        claudeCode,
      );
      addTearDown(() async {
        controller.dispose();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      final draft = controller.newProfile();
      expect(controller.state.profiles, isEmpty);

      final refreshes = [
        controller.refreshCodexVersions(draft.id),
        controller.refreshOpenCodeVersions(draft.id),
        controller.refreshClaudeCodeVersions(draft.id),
      ];
      expect(controller.state.codexVersionsLoading, isTrue);
      expect(controller.state.openCodeVersionsLoading, isTrue);
      expect(controller.state.claudeCodeVersionsLoading, isTrue);
      codex.response.complete(['0.162.1', '0.162.0']);
      openCode.response.complete(['1.18.11', '1.18.10']);
      claudeCode.response.complete(['2.1.293', '2.1.292']);
      await Future.wait(refreshes);

      expect(controller.state.codexVersions, ['0.162.1', '0.162.0']);
      expect(controller.state.openCodeVersions, ['1.18.11', '1.18.10']);
      expect(controller.state.claudeCodeVersions, ['2.1.293', '2.1.292']);
      expect(controller.state.codexVersionsLoading, isFalse);
      expect(controller.state.openCodeVersionsLoading, isFalse);
      expect(controller.state.claudeCodeVersionsLoading, isFalse);
      expect(controller.state.profiles, isEmpty);
      expect(store.writes, isEmpty);
    },
  );

  for (final kind in [AgentKind.openCode, AgentKind.claudeCode]) {
    test(
      '${kind.label} version persists and reaches the installation target',
      () async {
        final profile = _firstProfile.copyWith(
          activeAgent: kind,
          workspacePromptShown: true,
          codexVersion: '0.162.0',
          openCodeVersion: '1.18.10',
          claudeCodeVersion: '2.1.292',
        );
        final oldVersion = kind == AgentKind.openCode ? '1.18.10' : '2.1.292';
        final newVersion = kind == AgentKind.openCode ? '1.18.11' : '2.1.293';
        final store = _MemoryProfileStore(
          StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
        );
        final host = _FingerprintClient();
        final connections = ServerConnectionManager(clientFactory: () => host);
        final agent = _RuntimeAgent(runtimeKind: kind);
        final agents = AgentConnectionManager(
          connections,
          clientFactory: (_) => agent,
        );
        final controller = AppController(store, connections, agents);
        addTearDown(() async {
          controller.dispose();
          await agents.close();
          await connections.close();
        });
        await _waitUntilInitialized(controller);
        await controller.requestConnect(profile);
        await _waitUntil(() => controller.state.remoteSetup != null);
        expect(controller.state.remoteSetup?.agent, kind);
        expect(controller.state.remoteSetup?.targetVersion, oldVersion);

        if (kind == AgentKind.openCode) {
          await controller.changeOpenCodeVersion(profile.id, newVersion);
        } else {
          await controller.changeClaudeCodeVersion(profile.id, newVersion);
        }
        expect(controller.state.remoteSetup?.targetVersion, newVersion);
        expect(agent.inspectedVersions, [oldVersion, newVersion]);
        final saved = store.value.profiles.single;
        expect(saved.codexVersion, profile.codexVersion);
        expect(
          saved.openCodeVersion,
          kind == AgentKind.openCode ? newVersion : profile.openCodeVersion,
        );
        expect(
          saved.claudeCodeVersion,
          kind == AgentKind.claudeCode ? newVersion : profile.claudeCodeVersion,
        );

        agent.installGate = Completer<void>();
        final installation = controller.installRemoteSetup(
          'http://127.0.0.1:7890',
        );
        await _waitUntil(() => controller.state.setupInProgress);
        controller.minimizeRemoteSetup();
        await expectLater(
          controller.changeAgentVersion(profile.id, kind, oldVersion),
          throwsStateError,
        );
        expect(
          controller.state.agentSetupStates.values.single.prompt?.targetVersion,
          newVersion,
        );
        agent.installGate!.complete();
        await installation;
        expect(agent.installedVersion, newVersion);
        expect(agent.inspectedVersions, [oldVersion, newVersion, newVersion]);
        expect(agent.connected, isTrue);
        expect(controller.state.remoteSetup, isNull);
        expect(store.value.profiles.single.proxyUrl, 'http://127.0.0.1:7890');
      },
    );
  }

  test(
    'OpenCode version change preserves connected Codex and Claude lanes',
    () async {
      final profile = _firstProfile.copyWith(
        workspacePromptShown: true,
        codexVersion: '0.162.0',
        openCodeVersion: '1.18.10',
        claudeCodeVersion: '2.1.292',
      );
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FingerprintClient();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final runtimes = {
        for (final kind in AgentKind.values)
          kind: _RuntimeAgent(runtimeKind: kind)
            ..installed = true
            ..installedVersion = switch (kind) {
              AgentKind.codex => profile.codexVersion,
              AgentKind.openCode => profile.openCodeVersion,
              AgentKind.claudeCode => profile.claudeCodeVersion,
            },
      };
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => runtimes[kind]!,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      await _waitUntil(() => runtimes[AgentKind.codex]!.connected);
      controller.selectAgent(AgentKind.claudeCode);
      await _waitUntil(() => runtimes[AgentKind.claudeCode]!.connected);
      controller.selectAgent(AgentKind.openCode);
      await _waitUntil(() => runtimes[AgentKind.openCode]!.connected);
      final unaffected = [AgentKind.codex, AgentKind.claudeCode];
      final before = {
        for (final kind in unaffected)
          kind: (runtimes[kind]!.connectCount, runtimes[kind]!.disconnectCount),
      };

      await controller.changeOpenCodeVersion(profile.id, '1.18.11');

      expect(store.value.profiles.single.openCodeVersion, '1.18.11');
      expect(controller.state.remoteSetup?.agent, AgentKind.openCode);
      expect(controller.state.remoteSetup?.targetVersion, '1.18.11');
      await controller.installRemoteSetup('');
      expect(runtimes[AgentKind.openCode]!.installedVersion, '1.18.11');
      expect(runtimes[AgentKind.openCode]!.connected, isTrue);
      for (final kind in unaffected) {
        expect(runtimes[kind]!.connected, isTrue);
        expect((
          runtimes[kind]!.connectCount,
          runtimes[kind]!.disconnectCount,
        ), before[kind]);
        expect(
          controller
              .state
              .agentConnectionStates[AgentConnectionKey(
                profileId: profile.id,
                agent: kind,
              )]
              ?.phase,
          ConnectionPhase.connected,
        );
      }
    },
  );

  test(
    'slow version persistence cannot load a superseded lane target',
    () async {
      final profile = _firstProfile.copyWith(
        activeAgent: AgentKind.openCode,
        workspacePromptShown: true,
        openCodeVersion: '1.18.10',
      );
      final store = _BlockingFirstSaveProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final connections = ServerConnectionManager(
        clientFactory: _FingerprintClient.new,
      );
      final runtime = _RuntimeAgent(runtimeKind: AgentKind.openCode);
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (_) => runtime,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        if (!store.releaseFirstSave.isCompleted) {
          store.releaseFirstSave.complete();
        }
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await connections.connect(profile);

      final older = controller.changeOpenCodeVersion(profile.id, '1.18.11');
      await store.firstSaveStarted.future;
      final newer = controller.changeOpenCodeVersion(profile.id, '1.18.12');
      await _drainAsyncWork();
      expect(runtime.inspectedVersions, isEmpty);
      store.releaseFirstSave.complete();
      await Future.wait([older, newer]);

      expect(controller.state.profiles.single.openCodeVersion, '1.18.12');
      expect(store.value.profiles.single.openCodeVersion, '1.18.12');
      expect(runtime.inspectedVersions, ['1.18.12']);
      expect(controller.state.remoteSetup?.agent, AgentKind.openCode);
      expect(controller.state.remoteSetup?.targetVersion, '1.18.12');
      expect(store.maximumActiveSaves, 1);
    },
  );

  test(
    'slow version persistence preserves concurrent changes in separate lanes',
    () async {
      final profile = _firstProfile.copyWith(
        activeAgent: AgentKind.openCode,
        workspacePromptShown: true,
        codexVersion: '0.162.0',
        openCodeVersion: '1.18.10',
        claudeCodeVersion: '2.1.292',
      );
      final store = _BlockingFirstSaveProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final connections = ServerConnectionManager(
        clientFactory: _FingerprintClient.new,
      );
      final runtimes = {
        for (final kind in AgentKind.values)
          kind: _RuntimeAgent(runtimeKind: kind),
      };
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => runtimes[kind]!,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        if (!store.releaseFirstSave.isCompleted) {
          store.releaseFirstSave.complete();
        }
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await connections.connect(profile);

      final openCode = controller.changeOpenCodeVersion(profile.id, '1.18.11');
      final claude = controller.changeClaudeCodeVersion(profile.id, '2.1.293');
      await store.firstSaveStarted.future;
      await _drainAsyncWork();
      store.releaseFirstSave.complete();
      await Future.wait([openCode, claude]);

      for (final saved in [
        controller.state.profiles.single,
        store.value.profiles.single,
      ]) {
        expect(saved.codexVersion, '0.162.0');
        expect(saved.openCodeVersion, '1.18.11');
        expect(saved.claudeCodeVersion, '2.1.293');
      }
      for (final kind in [AgentKind.openCode, AgentKind.claudeCode]) {
        final expected = kind == AgentKind.openCode ? '1.18.11' : '2.1.293';
        final key = AgentConnectionKey(profileId: profile.id, agent: kind);
        expect(runtimes[kind]!.inspectedVersions, [expected]);
        expect(
          controller.state.agentSetupStates[key]?.prompt?.targetVersion,
          expected,
        );
      }
      expect(runtimes[AgentKind.codex]!.inspectedVersions, isEmpty);
      expect(store.maximumActiveSaves, 1);
      expect(controller.state.error, isNull);
    },
  );

  test(
    'probes, installs, verifies, and connects the managed runtime',
    () async {
      final profile = _firstProfile.copyWith(
        workspacePromptShown: true,
        codexVersion: '0.162.0',
      );
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FingerprintClient();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _RuntimeAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      await controller.requestConnect(profile);
      await _waitUntil(() => controller.state.remoteSetup != null);

      expect(controller.state.remoteSetup?.home, '/root');
      expect(controller.state.remoteSetup?.architecture, 'x86_64');
      expect(controller.state.remoteSetup?.targetVersion, '0.162.0');
      expect(controller.state.setupInProgress, isFalse);
      expect(agent.inspectCalls, 1);
      expect(agent.connected, isFalse);

      await controller.changeCodexVersion(profile.id, '0.162.1');
      expect(controller.state.remoteSetup?.targetVersion, '0.162.1');
      expect(agent.inspectCalls, 2);

      await controller.installRemoteSetup('http://127.0.0.1:7890');

      expect(agent.installCalls, 1);
      expect(agent.inspectCalls, 3);
      expect(agent.installedProxy, 'http://127.0.0.1:7890');
      expect(agent.installedVersion, '0.162.1');
      expect(
        agent.connectedRemoteCommand,
        "'/root/.local/bin/codex-remote' app-server --listen stdio://",
      );
      expect(agent.connected, isTrue);
      expect(controller.state.remoteSetup, isNull);
      expect(controller.state.agentSetupStates, isEmpty);
      expect(controller.state.threads, isNotEmpty);
      expect(store.value.profiles.single.proxyUrl, 'http://127.0.0.1:7890');
    },
  );

  test(
    'minimized install retains its target and failure can retry a new version',
    () async {
      final profile = _firstProfile.copyWith(
        workspacePromptShown: true,
        codexVersion: '0.162.1',
      );
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FingerprintClient();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final agent = _RuntimeAgent()..installGate = Completer<void>();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      await _waitUntil(() => controller.state.remoteSetup != null);

      agent.failNextInstall = true;
      final install = controller.installRemoteSetup(
        'https://proxy.example:8443',
      );
      await _waitUntil(() => controller.state.setupInProgress);
      expect(controller.state.setupProgressPercent, 38);
      expect(controller.state.setupDownloadPercent, 37);
      expect(controller.state.remoteSetup?.targetVersion, '0.162.1');

      controller.minimizeRemoteSetup();
      expect(controller.state.remoteSetup, isNull);
      expect(controller.state.agentSetupStates.values.single.minimized, isTrue);
      expect(controller.state.agentSetupStates.values.single.percent, 38);
      expect(
        controller.state.agentSetupStates.values.single.downloadPercent,
        37,
      );
      await expectLater(
        controller.saveProfile(
          controller.state.profiles.single.copyWith(codexVersion: '0.162.0'),
        ),
        throwsStateError,
      );
      expect(controller.state.profiles.single.codexVersion, '0.162.1');
      expect(store.value.profiles.single.codexVersion, '0.162.1');
      expect(
        controller.state.agentSetupStates.values.single.prompt?.targetVersion,
        '0.162.1',
      );
      expect(
        controller.state.agentSetupStates.values.single.inProgress,
        isTrue,
      );
      controller.resumeRemoteSetup();
      expect(controller.state.remoteSetup, isNotNull);
      expect(controller.state.setupInProgress, isTrue);
      expect(controller.state.setupProgressPercent, 38);
      expect(controller.state.setupDownloadPercent, 37);
      expect(controller.state.remoteSetup?.targetVersion, '0.162.1');
      controller.minimizeRemoteSetup();
      await controller.ensureActiveAgent();
      expect(controller.state.remoteSetup, isNotNull);
      expect(controller.state.setupInProgress, isTrue);

      agent.installGate!.complete();
      await install;
      expect(controller.state.setupInProgress, isFalse);
      expect(controller.state.setupProgress, '安装失败');
      expect(controller.state.setupProgressDetail, contains('模拟下载失败'));

      agent.installGate = null;
      await controller.changeCodexVersion(profile.id, '0.162.0');
      expect(controller.state.remoteSetup?.targetVersion, '0.162.0');
      expect(controller.state.profiles.single.codexVersion, '0.162.0');
      await controller.installRemoteSetup('https://proxy.example:8443');
      expect(agent.installCalls, 2);
      expect(agent.installedVersion, '0.162.0');
      expect(agent.connected, isTrue);
      expect(controller.state.remoteSetup, isNull);
    },
  );

  test(
    'version change discards a suspended probe for the previous target',
    () async {
      final profile = _firstProfile.copyWith(
        workspacePromptShown: true,
        codexVersion: '0.162.0',
      );
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FingerprintClient();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final inspectGate = Completer<void>();
      final agent = _RuntimeAgent()..inspectGate = inspectGate;
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => agent,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        if (!inspectGate.isCompleted) inspectGate.complete();
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);

      final connect = controller.requestConnect(profile);
      await _waitUntil(() => agent.inspectCalls == 1);
      expect(controller.state.remoteSetup, isNull);
      final change = controller.changeCodexVersion(profile.id, '0.162.1');
      await _waitUntil(
        () => controller.state.profiles.single.codexVersion == '0.162.1',
      );
      inspectGate.complete();
      await connect;
      await change;
      await _drainAsyncWork();

      expect(agent.inspectedVersions, ['0.162.0', '0.162.1']);
      expect(controller.state.remoteSetup?.targetVersion, '0.162.1');
      expect(
        controller.state.agentSetupStates.values.single.prompt?.targetVersion,
        '0.162.1',
      );
      expect(controller.state.error, isNull);
      await controller.installRemoteSetup('');
      expect(agent.installedVersion, '0.162.1');
      expect(agent.connected, isTrue);
      expect(controller.state.remoteSetup, isNull);
    },
  );

  test('opens a child Agent from a root conversation', () async {
    final harness = await _createSubAgentHarness();

    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'Worker',
    );

    expect(harness.controller.state.screen, AppScreen.agentWork);
    expect(harness.controller.state.activeAgentName, 'Worker');
    expect(
      harness.controller.state.timeline,
      _SubAgentNavigationAgent.childTimeline,
    );
    expect(
      harness.controller.state.tokenUsage,
      _SubAgentNavigationAgent.childUsage,
    );
    expect(
      harness.agent.resumeCount(_SubAgentNavigationAgent.childThread.id),
      1,
    );
  });

  test('child resume and cache discard inherited root turns', () async {
    final harness = await _createSubAgentHarness();
    final gate = harness.agent.gateNextResume(
      _SubAgentNavigationAgent.childThread.id,
    );
    harness.controller.openSubAgentThread(
      _SubAgentNavigationAgent.childThread.id,
      'History worker',
    );
    await _waitUntil(
      () =>
          harness.agent.resumeCount(_SubAgentNavigationAgent.childThread.id) ==
          1,
    );
    gate.complete(
      const AgentSession(
        thread: _SubAgentNavigationAgent.childThread,
        timeline: <TimelineEntry>[
          ..._SubAgentNavigationAgent.rootTimeline,
          ..._SubAgentNavigationAgent.childTimeline,
        ],
      ),
    );
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id ==
              _SubAgentNavigationAgent.childThread.id &&
          !harness.controller.state.loading,
    );

    expect(
      harness.controller.state.timeline,
      _SubAgentNavigationAgent.childTimeline,
    );
    expect(harness.controller.state.screen, AppScreen.agentWork);

    harness.controller.backFromSubAgentThread();
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id ==
              _SubAgentNavigationAgent.rootThread.id &&
          !harness.controller.state.loading,
    );
    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'History worker',
    );
    expect(
      harness.controller.state.timeline,
      _SubAgentNavigationAgent.childTimeline,
    );
  });

  test('restores parent approvals received while a child is visible', () async {
    final agent = _ApprovalAgent();
    final harness = await _createSubAgentHarness(agent: agent);
    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'Worker',
    );
    agent.emitApproval(requestId: 'parent-request', threadId: 'root-thread');
    await _drainAsyncWork();
    expect(harness.controller.state.approvalQueue, isEmpty);

    harness.controller.backFromSubAgentThread();
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id == 'root-thread' &&
          !harness.controller.state.loading,
    );

    expect(harness.controller.state.approval?.requestId, 'parent-request');
    await harness.controller.answerApproval(true);
    expect(agent.answeredPrompts.single.threadId, 'root-thread');
  });

  test('keeps parent edits made while returning from a child', () async {
    final harness = await _createSubAgentHarness();
    harness.controller.setComposerDraft('old parent draft');
    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'Worker',
    );
    final rootGate = harness.agent.gateNextResume('root-thread');
    harness.controller.backFromSubAgentThread();
    await _waitUntil(() => harness.agent.resumeCount('root-thread') == 2);
    harness.controller.setComposerDraft('new parent draft');
    harness.controller.selectThreadModel('new-parent-model', effort: 'high');
    rootGate.complete(_SubAgentNavigationAgent.sessions['root-thread']!);
    await _waitUntil(() => !harness.controller.state.loading);
    expect(harness.controller.state.composerDraft, 'new parent draft');
    expect(harness.controller.state.selectedModel, 'new-parent-model');
    expect(harness.controller.state.selectedEffort, 'high');
  });

  test(
    'reconnect during nested return does not strand a pending back frame',
    () async {
      final host = _ReconnectableHost();
      final harness = await _createSubAgentHarness(host: host);
      await _openSubAgent(
        harness,
        _SubAgentNavigationAgent.childThread,
        'Worker',
      );
      await _openSubAgent(
        harness,
        _SubAgentNavigationAgent.grandchildThread,
        'Reviewer',
      );
      final oldReturn = harness.agent.gateNextResume('child-thread');
      harness.controller.backFromSubAgentThread();
      await _waitUntil(() => harness.agent.resumeCount('child-thread') == 2);
      host.drop(StateError('network changed during return'));
      await _waitUntil(
        () =>
            host.connectCount == 2 &&
            harness.agent.resumeCount('child-thread') == 3 &&
            !harness.controller.state.loading,
      );
      oldReturn.complete(_SubAgentNavigationAgent.sessions['child-thread']!);
      await _drainAsyncWork();
      harness.controller.backFromSubAgentThread();
      await _drainAsyncWork();
      expect(harness.controller.state.activeThread?.id, 'root-thread');
      expect(harness.controller.state.screen, AppScreen.work);
    },
  );

  test(
    'failed parent return keeps child output received during resume',
    () async {
      final agent = _LiveSubAgentNavigationAgent();
      final harness = await _createSubAgentHarness(agent: agent);
      await _openSubAgent(
        harness,
        _SubAgentNavigationAgent.childThread,
        'Worker',
      );
      final rootGate = agent.gateNextResume('root-thread');
      harness.controller.backFromSubAgentThread();
      await _waitUntil(() => agent.resumeCount('root-thread') == 2);
      agent.emitNotification('item/completed', {
        'threadId': 'child-thread',
        'turnId': 'child-turn',
        'item': {
          'id': 'late-result',
          'type': 'agentMessage',
          'text': 'Child finished while returning',
        },
      });
      await _drainAsyncWork();
      rootGate.completeError(StateError('parent unavailable'));
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == 'child-thread' &&
            !harness.controller.state.loading,
      );
      expect(
        harness.controller.state.timeline.map((entry) => entry.text),
        contains('Child finished while returning'),
      );
      expect(harness.controller.state.error, contains('parent unavailable'));
    },
  );

  test('child pages do not allow stopping a child turn', () async {
    final agent = _LiveSubAgentNavigationAgent();
    final harness = await _createSubAgentHarness(agent: agent);
    agent.emitNotification('turn/started', {
      'threadId': 'root-thread',
      'turn': {'id': 'parent-turn'},
    });
    await _drainAsyncWork();
    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'Worker',
    );
    agent.emitNotification('turn/started', {
      'threadId': 'child-thread',
      'turn': {'id': 'child-turn'},
    });
    await _drainAsyncWork();
    await harness.controller.stopMessage();
    expect(agent.interruptedThreadId, isNull);
    expect(agent.interruptedTurnId, isNull);
    expect(harness.controller.state.turnTiming?.stopped, isNot(true));
    final rootGate = agent.gateNextResume('root-thread');
    harness.controller.backFromSubAgentThread();
    await _waitUntil(() => agent.resumeCount('root-thread') == 2);
    expect(harness.controller.state.activeTurnId, 'parent-turn');
    expect(harness.controller.state.running, isTrue);
    rootGate.complete(_SubAgentNavigationAgent.sessions['root-thread']!);
    await _waitUntil(() => !harness.controller.state.loading);
  });

  test(
    'reconnect inside a grandchild preserves the full return chain',
    () async {
      final host = _ReconnectableHost();
      final harness = await _createSubAgentHarness(host: host);
      await _openSubAgent(
        harness,
        _SubAgentNavigationAgent.childThread,
        'Worker',
      );
      await _openSubAgent(
        harness,
        _SubAgentNavigationAgent.grandchildThread,
        'Reviewer',
      );
      host.drop(StateError('temporary disconnect'));
      await _waitUntil(
        () =>
            host.connectCount == 2 &&
            harness.agent.resumeCount('grandchild-thread') == 2 &&
            !harness.controller.state.loading,
      );
      expect(harness.controller.state.activeThread?.id, 'grandchild-thread');
      harness.controller.backFromSubAgentThread();
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == 'child-thread' &&
            !harness.controller.state.loading,
      );
      harness.controller.backFromSubAgentThread();
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == 'root-thread' &&
            !harness.controller.state.loading,
      );
      expect(harness.controller.state.screen, AppScreen.work);
    },
  );

  test('isolates parent and child workspace diffs across navigation', () async {
    final agent = _LiveSubAgentNavigationAgent();
    final harness = await _createSubAgentHarness(agent: agent);
    agent.emitNotification('turn/diff/updated', {
      'threadId': 'root-thread',
      'diff': '+parent change',
    });
    await _drainAsyncWork();
    expect(harness.controller.state.aggregateDiff, '+parent change');
    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'Worker',
    );
    expect(harness.controller.state.aggregateDiff, isEmpty);
    agent.emitNotification('turn/diff/updated', {
      'threadId': 'child-thread',
      'diff': '+child change',
    });
    await _drainAsyncWork();
    harness.controller.backFromSubAgentThread();
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id == 'root-thread' &&
          !harness.controller.state.loading,
    );
    expect(harness.controller.state.aggregateDiff, '+parent change');
  });

  test('child new turn restarts only its latest parent activity', () async {
    final agent = _LiveSubAgentNavigationAgent();
    final harness = await _createSubAgentHarness(agent: agent);
    agent.emitChildActivity(
      status: 'interrupted',
      parentTurn: 'older-parent-turn',
    );
    agent.emitChildActivity(status: 'completed');
    await _drainAsyncWork();
    agent.emitChildTurn('child-old', completedStatus: 'completed');
    agent.emitChildTurn('child-new');
    await _drainAsyncWork();
    final rows = harness.controller.state.timeline
        .where((e) => e.kind == TimelineKind.subAgent)
        .toList();
    expect(rows.first.id, 'spawn-child');
    expect(rows.map((e) => e.status), ['', 'interrupted', 'running']);
    agent.emitChildTurn('child-old', completedStatus: 'completed');
    agent.emitChildTurn('child-old');
    agent.emitNotification('thread/status/changed', {
      'threadId': 'child-thread',
      'status': 'idle',
    });
    await _drainAsyncWork();
    expect(harness.controller.state.timeline.last.status, 'running');
    agent.emitChildTurn('child-new', completedStatus: 'failed');
    await _drainAsyncWork();
    expect(harness.controller.state.timeline.last.status, 'errored');
    agent.emitChildTurn('child-third');
    agent.emitChildTurn('child-third', completedStatus: 'interrupted');
    await _drainAsyncWork();
    expect(harness.controller.state.timeline.last.status, 'interrupted');
    agent.emitChildTurn('child-third');
    await _drainAsyncWork();
    expect(harness.controller.state.timeline.last.status, 'interrupted');
  });

  test(
    'background parent cache follows child restart and ignores older completion',
    () async {
      final agent = _LiveSubAgentNavigationAgent();
      final harness = await _createSubAgentHarness(agent: agent);
      agent.emitChildActivity(status: 'completed');
      agent.emitChildTurn('child-old', completedStatus: 'completed');
      await _drainAsyncWork();
      await _openSubAgent(
        harness,
        _SubAgentNavigationAgent.childThread,
        'Worker',
      );
      agent.emitChildTurn('child-new');
      agent.emitChildTurn('child-old', completedStatus: 'completed');
      await _drainAsyncWork();
      expect(harness.controller.state.activeTurnId, 'child-new');
      expect(harness.controller.state.running, isTrue);
      final rootGate = agent.gateNextResume('root-thread');
      harness.controller.backFromSubAgentThread();
      await _waitUntil(() => agent.resumeCount('root-thread') == 2);
      expect(harness.controller.state.timeline.last.status, 'running');
      rootGate.completeError(StateError('keep child visible for this test'));
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == 'child-thread' &&
            !harness.controller.state.loading,
      );
      expect(harness.controller.state.running, isTrue);
    },
  );

  test(
    'child terminal history is isolated between profiles with equal thread ids',
    () async {
      final firstAgent = _LiveSubAgentNavigationAgent();
      final secondAgent = _LiveSubAgentNavigationAgent();
      var clientsCreated = 0;
      final second = _secondProfile.copyWith(workspacePromptShown: true);
      final harness = await _createSubAgentHarness(
        agent: firstAgent,
        storedProfiles: StoredProfiles(
          profiles: [
            _firstProfile.copyWith(workspacePromptShown: true),
            second,
          ],
          selectedProfileId: 'first',
        ),
        clientFactory: (_) => clientsCreated++ == 0 ? firstAgent : secondAgent,
      );
      firstAgent.emitChildActivity(status: 'completed');
      firstAgent.emitChildTurn('shared-old', completedStatus: 'completed');
      firstAgent.emitChildTurn('first-new');
      await _drainAsyncWork();
      await harness.controller.requestConnect(second);
      await harness.controller.ensureActiveAgent();
      harness.controller.openThread(_SubAgentNavigationAgent.rootThread);
      await _waitUntil(
        () =>
            harness.controller.state.selectedProfileId == second.id &&
            harness.controller.state.activeThread?.id == 'root-thread' &&
            secondAgent.resumeCount('root-thread') == 1 &&
            !harness.controller.state.loading,
      );
      secondAgent.emitChildActivity();
      secondAgent.emitChildTurn('shared-old');
      secondAgent.emitChildTurn('shared-old', completedStatus: 'errored');
      await _drainAsyncWork();
      expect(harness.controller.state.timeline.last.status, 'errored');
      firstAgent.emitChildTurn('first-new', completedStatus: 'completed');
      await _drainAsyncWork();
      expect(harness.controller.state.timeline.last.status, 'errored');
    },
  );

  test('persists model and reasoning effort for the active thread', () async {
    final harness = await _createSubAgentHarness();
    final preferenceKey = threadPreferenceKey(
      harness.profile.id,
      AgentKind.codex,
      _SubAgentNavigationAgent.rootThread.id,
    );

    harness.controller.selectThreadModel('gpt-5.2-codex', effort: 'medium');
    await _waitUntil(
      () =>
          harness.store.value.threadModelPreferences[preferenceKey] ==
          const ThreadModelPreference(model: 'gpt-5.2-codex', effort: 'medium'),
    );
    expect(harness.controller.state.selectedModel, 'gpt-5.2-codex');
    expect(harness.controller.state.selectedEffort, 'medium');

    harness.controller.selectThreadEffort('high');
    await _waitUntil(
      () =>
          harness.store.value.threadModelPreferences[preferenceKey]?.effort ==
          'high',
    );
    expect(harness.controller.state.selectedModel, 'gpt-5.2-codex');
    expect(harness.controller.state.selectedEffort, 'high');
  });

  test(
    'Claude model, effort and settings stay in their own Agent lane',
    () async {
      final profile = _firstProfile.copyWith(workspacePromptShown: true);
      final store = _MemoryProfileStore(
        StoredProfiles(profiles: [profile], selectedProfileId: profile.id),
      );
      final host = _FingerprintClient();
      final connections = ServerConnectionManager(clientFactory: () => host);
      final claude = _ClaudeSettingsAgent()
        ..readValue = const AgentGlobalSettings(
          modelProvider: 'anthropic',
          model: 'm-claude',
          hasStoredAuthentication: true,
        )
        ..modelList = const [
          AgentModel(id: 'm-claude', model: 'm-claude', isDefault: true),
          AgentModel(
            id: 'claude-opus-5-5',
            model: 'claude-opus-5-5',
            defaultEffort: 'medium',
            efforts: ['low', 'medium', 'high', 'xhigh', 'max'],
          ),
          AgentModel(id: 'claude-haiku-4-5', model: 'claude-haiku-4-5'),
        ];
      final codex = _FailingTurnAgent();
      final agents = AgentConnectionManager(
        connections,
        clientFactory: (kind) => kind == AgentKind.claudeCode ? claude : codex,
      );
      final controller = AppController(store, connections, agents);
      addTearDown(() async {
        controller.dispose();
        await agents.close();
        await connections.close();
      });
      await _waitUntilInitialized(controller);
      await controller.requestConnect(profile);
      controller.selectAgent(AgentKind.claudeCode);
      await controller.ensureActiveAgent();
      await controller.showAgentSettings();
      await controller.saveAgentSettings(
        baseUrl: 'https://claude.example',
        apiKey: '',
        proxyUrl: '',
        defaultModel: 'claude-opus-5-5',
        defaultSubagentModel: '  claude-haiku-4-5  ',
        defaultReasoningEffort: 'MAX',
        testModel: 'claude-opus-5-5',
        websocketPolicy: 'auto',
        preserveCurrentProvider: true,
        contextLimit: 0,
      );
      expect(claude.writtenDefaultModel, 'claude-opus-5-5');
      expect(claude.writtenDefaultEffort, 'max');
      expect(host.connected, isTrue);
      expect(
        store.value.profiles.single
            .modelSettings(AgentKind.codex)
            .preferredModel,
        isEmpty,
      );
      expect(
        store.value.profiles.single
            .modelSettings(AgentKind.claudeCode)
            .preferredEffort,
        'max',
      );
      expect(
        store.value.profiles.single
            .modelSettings(AgentKind.claudeCode)
            .preferredSubagentModel,
        'claude-haiku-4-5',
      );
      controller.openThread(_FailingTurnAgent.thread);
      await _waitUntil(
        () =>
            controller.state.activeThread != null && !controller.state.loading,
      );
      controller.selectThreadModel('claude-opus-5-5', effort: 'xhigh');
      final preferenceKey = threadPreferenceKey(
        profile.id,
        AgentKind.claudeCode,
        _FailingTurnAgent.thread.id,
      );
      await _waitUntil(
        () =>
            store.value.threadModelPreferences[preferenceKey]?.effort ==
            'xhigh',
      );
      await controller.sendMessage(text: 'Opus test');
      expect(claude.startedModel, 'claude-opus-5-5');
      expect(claude.startedEffort, 'xhigh');
      // 子 Agent 模型只由设置页全局默认决定，会话级不再有覆盖入口；
      // 每次发送都直接用偏好里的 preferredSubagentModel。
      expect(claude.startedSubagentModel, 'claude-haiku-4-5');
      // 会话偏好里只保留主模型和思考强度，不再持久化子模型覆盖。
      expect(
        store.value.threadModelPreferences[preferenceKey]?.model,
        'claude-opus-5-5',
      );
      // A model whose metadata omits supportedReasoningEfforts still keeps the
      // requested 思考强度：CLI 才是档位的权威，上游没暴露元数据不等于不能用。
      controller.selectThreadModel('claude-haiku-4-5');
      expect(controller.state.selectedEffort, 'xhigh');
      await controller.sendMessage(text: 'Haiku test');
      expect(claude.startedModel, 'claude-haiku-4-5');
      expect(claude.startedEffort, 'xhigh');
      // 目录里没有这个别名时同样保留，档位由 CLI 校验。
      controller.selectThreadModel('my-deployment');
      expect(controller.state.selectedModel, 'my-deployment');
      expect(controller.state.selectedEffort, 'xhigh');
      controller.selectThreadEffort('ultra');
      expect(controller.state.error, contains('Claude Code'));
    },
  );

  test(
    'returns through two nested Agent conversations one level at a time',
    () async {
      final harness = await _createSubAgentHarness();
      await _openSubAgent(
        harness,
        _SubAgentNavigationAgent.childThread,
        'Worker',
      );
      await _openSubAgent(
        harness,
        _SubAgentNavigationAgent.grandchildThread,
        'Reviewer',
      );

      harness.controller.backFromSubAgentThread();
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id ==
                _SubAgentNavigationAgent.childThread.id &&
            !harness.controller.state.loading,
      );

      expect(harness.controller.state.screen, AppScreen.agentWork);
      expect(harness.controller.state.activeAgentName, 'Worker');
      expect(
        harness.controller.state.timeline,
        _SubAgentNavigationAgent.childTimeline,
      );
      expect(
        harness.controller.state.tokenUsage,
        _SubAgentNavigationAgent.childUsage,
      );

      harness.controller.backFromSubAgentThread();
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id ==
                _SubAgentNavigationAgent.rootThread.id &&
            !harness.controller.state.loading,
      );

      expect(harness.controller.state.screen, AppScreen.work);
      expect(harness.controller.state.activeAgentName, isNull);
      expect(
        harness.controller.state.timeline,
        _SubAgentNavigationAgent.rootTimeline,
      );
      expect(
        harness.controller.state.tokenUsage,
        _SubAgentNavigationAgent.rootUsage,
      );
    },
  );

  test('returns to the parent while the child is still loading', () async {
    final harness = await _createSubAgentHarness();
    final childGate = harness.agent.gateNextResume(
      _SubAgentNavigationAgent.childThread.id,
    );

    harness.controller.openSubAgentThread(
      _SubAgentNavigationAgent.childThread.id,
      'Worker',
    );
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id ==
              _SubAgentNavigationAgent.childThread.id &&
          harness.controller.state.loading &&
          harness.agent.resumeCount(_SubAgentNavigationAgent.childThread.id) ==
              1,
    );

    harness.controller.backFromSubAgentThread();
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id ==
              _SubAgentNavigationAgent.rootThread.id &&
          !harness.controller.state.loading,
    );

    childGate.complete(
      _SubAgentNavigationAgent.sessions[_SubAgentNavigationAgent
          .childThread
          .id]!,
    );
    await _waitUntil(
      () =>
          harness.agent.completedResumeCount(
            _SubAgentNavigationAgent.childThread.id,
          ) ==
          1,
    );
    await _drainAsyncWork();

    expect(
      harness.controller.state.activeThread?.id,
      _SubAgentNavigationAgent.rootThread.id,
    );
    expect(
      harness.controller.state.timeline,
      _SubAgentNavigationAgent.rootTimeline,
    );
    expect(
      harness.controller.state.tokenUsage,
      _SubAgentNavigationAgent.rootUsage,
    );
  });

  test('coalesces repeated parent returns while resume is pending', () async {
    final harness = await _createSubAgentHarness();
    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'Worker',
    );
    final rootGate = harness.agent.gateNextResume(
      _SubAgentNavigationAgent.rootThread.id,
    );
    final priorRootResumes = harness.agent.resumeCount(
      _SubAgentNavigationAgent.rootThread.id,
    );

    harness.controller.backFromSubAgentThread();
    await _waitUntil(
      () =>
          harness.agent.resumeCount(_SubAgentNavigationAgent.rootThread.id) ==
          priorRootResumes + 1,
    );
    harness.controller.backFromSubAgentThread();
    await _drainAsyncWork();

    expect(
      harness.agent.resumeCount(_SubAgentNavigationAgent.rootThread.id),
      priorRootResumes + 1,
    );

    rootGate.complete(
      _SubAgentNavigationAgent.sessions[_SubAgentNavigationAgent
          .rootThread
          .id]!,
    );
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id ==
              _SubAgentNavigationAgent.rootThread.id &&
          !harness.controller.state.loading,
    );
    expect(harness.controller.state.screen, AppScreen.work);
  });

  test(
    'restores the child after parent resume fails and allows retry',
    () async {
      final harness = await _createSubAgentHarness();
      await _openSubAgent(
        harness,
        _SubAgentNavigationAgent.childThread,
        'Worker',
      );
      final rootGate = harness.agent.gateNextResume(
        _SubAgentNavigationAgent.rootThread.id,
      );
      final priorRootResumes = harness.agent.resumeCount(
        _SubAgentNavigationAgent.rootThread.id,
      );

      harness.controller.backFromSubAgentThread();
      await _waitUntil(
        () =>
            harness.agent.resumeCount(_SubAgentNavigationAgent.rootThread.id) ==
            priorRootResumes + 1,
      );
      rootGate.completeError(StateError('parent resume failed'));
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id ==
                _SubAgentNavigationAgent.childThread.id &&
            !harness.controller.state.loading &&
            harness.controller.state.error?.contains('parent resume failed') ==
                true,
      );

      expect(harness.controller.state.screen, AppScreen.agentWork);
      expect(harness.controller.state.activeAgentName, 'Worker');
      expect(
        harness.controller.state.timeline,
        _SubAgentNavigationAgent.childTimeline,
      );

      await _drainAsyncWork();
      harness.controller.backFromSubAgentThread();
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id ==
                _SubAgentNavigationAgent.rootThread.id &&
            !harness.controller.state.loading &&
            harness.agent.resumeCount(_SubAgentNavigationAgent.rootThread.id) ==
                priorRootResumes + 2,
      );

      expect(harness.controller.state.screen, AppScreen.work);
      expect(
        harness.controller.state.timeline,
        _SubAgentNavigationAgent.rootTimeline,
      );
      expect(harness.controller.state.error, isNull);
    },
  );

  test('never presents two consecutive mismatched resume responses', () async {
    final harness = await _createSubAgentHarness();
    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'Worker',
    );
    final firstGate = harness.agent.gateNextResume(
      _SubAgentNavigationAgent.rootThread.id,
    );
    final secondGate = harness.agent.gateNextResume(
      _SubAgentNavigationAgent.rootThread.id,
    );
    final priorRootResumes = harness.agent.resumeCount(
      _SubAgentNavigationAgent.rootThread.id,
    );
    const firstWrong = AgentSession(
      thread: AgentThread(id: 'wrong-one', title: 'Wrong one'),
      timeline: <TimelineEntry>[
        TimelineEntry(
          id: 'wrong-one-message',
          kind: TimelineKind.agentMessage,
          text: 'Wrong one content',
        ),
      ],
    );
    const secondWrong = AgentSession(
      thread: AgentThread(id: 'wrong-two', title: 'Wrong two'),
      timeline: <TimelineEntry>[
        TimelineEntry(
          id: 'wrong-two-message',
          kind: TimelineKind.agentMessage,
          text: 'Wrong two content',
        ),
      ],
    );

    harness.controller.backFromSubAgentThread();
    await _waitUntil(
      () =>
          harness.agent.resumeCount(_SubAgentNavigationAgent.rootThread.id) ==
          priorRootResumes + 1,
    );
    firstGate.complete(firstWrong);
    await _waitUntil(
      () =>
          harness.agent.resumeCount(_SubAgentNavigationAgent.rootThread.id) ==
          priorRootResumes + 2,
    );

    expect(
      harness.controller.state.activeThread?.id,
      _SubAgentNavigationAgent.rootThread.id,
    );
    expect(
      harness.controller.state.timeline,
      _SubAgentNavigationAgent.rootTimeline,
    );

    secondGate.complete(secondWrong);
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id ==
              _SubAgentNavigationAgent.childThread.id &&
          !harness.controller.state.loading &&
          harness.controller.state.error?.contains('服务器返回了其他会话') == true,
    );

    expect(
      harness.controller.state.timeline,
      _SubAgentNavigationAgent.childTimeline,
    );
    expect(
      harness.controller.state.timeline.map((entry) => entry.text),
      isNot(contains('Wrong one content')),
    );
    expect(
      harness.controller.state.timeline.map((entry) => entry.text),
      isNot(contains('Wrong two content')),
    );
  });

  test('keeps draft model effort and token usage isolated by thread', () async {
    final profile = _firstProfile.copyWith(workspacePromptShown: true);
    final rootKey = threadPreferenceKey(
      profile.id,
      AgentKind.codex,
      _SubAgentNavigationAgent.rootThread.id,
    );
    final childKey = threadPreferenceKey(
      profile.id,
      AgentKind.codex,
      _SubAgentNavigationAgent.childThread.id,
    );
    final harness = await _createSubAgentHarness(
      storedProfiles:
          StoredProfiles(
            profiles: [profile],
            selectedProfileId: profile.id,
            composerDrafts: const <String, String>{
              // Filled below with the profile-scoped keys.
            },
            threadModelPreferences: const <String, ThreadModelPreference>{},
          ).copyWith(
            composerDrafts: <String, String>{
              rootKey: 'root draft',
              childKey: 'child draft',
            },
            threadModelPreferences: <String, ThreadModelPreference>{
              rootKey: const ThreadModelPreference(
                model: 'root-model',
                effort: 'high',
              ),
              childKey: const ThreadModelPreference(
                model: 'child-model',
                effort: 'low',
              ),
            },
          ),
    );

    expect(harness.controller.state.composerDraft, 'root draft');
    expect(harness.controller.state.selectedModel, 'root-model');
    expect(harness.controller.state.selectedEffort, 'high');
    expect(
      harness.controller.state.tokenUsage,
      _SubAgentNavigationAgent.rootUsage,
    );

    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'Worker',
    );
    expect(harness.controller.state.composerDraft, 'child draft');
    expect(harness.controller.state.selectedModel, 'child-model');
    expect(harness.controller.state.selectedEffort, 'low');
    expect(
      harness.controller.state.tokenUsage,
      _SubAgentNavigationAgent.childUsage,
    );

    harness.controller.backFromSubAgentThread();
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id ==
              _SubAgentNavigationAgent.rootThread.id &&
          !harness.controller.state.loading,
    );
    expect(harness.controller.state.composerDraft, 'root draft');
    expect(harness.controller.state.selectedModel, 'root-model');
    expect(harness.controller.state.selectedEffort, 'high');
    expect(
      harness.controller.state.tokenUsage,
      _SubAgentNavigationAgent.rootUsage,
    );

    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'Worker',
    );
    expect(harness.controller.state.composerDraft, 'child draft');
    expect(harness.controller.state.selectedModel, 'child-model');
    expect(harness.controller.state.selectedEffort, 'low');
    expect(
      harness.controller.state.tokenUsage,
      _SubAgentNavigationAgent.childUsage,
    );
  });

  test('child pages ignore draft edits while parent drafts persist', () async {
    final harness = await _createSubAgentHarness();
    final rootKey = threadPreferenceKey(
      harness.profile.id,
      AgentKind.codex,
      _SubAgentNavigationAgent.rootThread.id,
    );
    final childKey = threadPreferenceKey(
      harness.profile.id,
      AgentKind.codex,
      _SubAgentNavigationAgent.childThread.id,
    );

    harness.controller.setComposerDraft('unsaved root draft');
    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'Worker',
    );
    harness.controller.setComposerDraft('unsaved child draft');
    harness.controller.backFromSubAgentThread();
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id ==
              _SubAgentNavigationAgent.rootThread.id &&
          !harness.controller.state.loading,
    );
    await _waitUntil(
      () =>
          harness.store.value.composerDrafts[rootKey] == 'unsaved root draft' &&
          !harness.store.value.composerDrafts.containsKey(childKey),
    );

    expect(harness.controller.state.composerDraft, 'unsaved root draft');
    await _openSubAgent(
      harness,
      _SubAgentNavigationAgent.childThread,
      'Worker',
    );
    expect(harness.controller.state.composerDraft, isEmpty);
  });

  test('drops a child resume that completes after switching servers', () async {
    final first = _firstProfile.copyWith(workspacePromptShown: true);
    final second = _secondProfile.copyWith(workspacePromptShown: true);
    final harness = await _createSubAgentHarness(
      storedProfiles: StoredProfiles(
        profiles: [first, second],
        selectedProfileId: first.id,
      ),
    );
    final childGate = harness.agent.gateNextResume(
      _SubAgentNavigationAgent.childThread.id,
    );
    harness.controller.openSubAgentThread(
      _SubAgentNavigationAgent.childThread.id,
      'Worker',
    );
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id ==
              _SubAgentNavigationAgent.childThread.id &&
          harness.controller.state.loading,
    );

    harness.controller.selectProfile(second.id);
    await _waitUntil(
      () =>
          harness.controller.state.selectedProfileId == second.id &&
          harness.controller.state.screen == AppScreen.servers,
    );
    final destinationTimeline = harness.controller.state.timeline;
    final destinationThreadId = harness.controller.state.activeThread?.id;

    childGate.complete(
      _SubAgentNavigationAgent.sessions[_SubAgentNavigationAgent
          .childThread
          .id]!,
    );
    await _waitUntil(
      () =>
          harness.agent.completedResumeCount(
            _SubAgentNavigationAgent.childThread.id,
          ) ==
          1,
    );
    await _drainAsyncWork();

    expect(harness.controller.state.selectedProfileId, second.id);
    expect(harness.controller.state.screen, AppScreen.servers);
    expect(harness.controller.state.activeThread?.id, destinationThreadId);
    expect(harness.controller.state.timeline, equals(destinationTimeline));
  });

  test('drops a child resume that completes after switching Agents', () async {
    final codexAgent = _SubAgentNavigationAgent();
    final openCodeAgent = _SubAgentNavigationAgent(
      agentKind: AgentKind.openCode,
    );
    final harness = await _createSubAgentHarness(
      agent: codexAgent,
      clientFactory: (kind) => switch (kind) {
        AgentKind.codex => codexAgent,
        AgentKind.openCode => openCodeAgent,
        AgentKind.claudeCode => codexAgent,
      },
    );
    final childGate = codexAgent.gateNextResume(
      _SubAgentNavigationAgent.childThread.id,
    );
    harness.controller.openSubAgentThread(
      _SubAgentNavigationAgent.childThread.id,
      'Worker',
    );
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id ==
              _SubAgentNavigationAgent.childThread.id &&
          harness.controller.state.loading,
    );

    harness.controller.selectAgent(AgentKind.openCode);
    final openCodeKey = AgentConnectionKey(
      profileId: harness.profile.id,
      agent: AgentKind.openCode,
    );
    await _waitUntil(
      () =>
          harness.controller.state.activeAgent == AgentKind.openCode &&
          harness.controller.state.agentConnectionStates[openCodeKey]?.phase ==
              ConnectionPhase.connected &&
          harness.controller.state.agentLoadingStates[openCodeKey] == false,
    );
    final destinationTimeline = harness.controller.state.timeline;
    final destinationThreadId = harness.controller.state.activeThread?.id;

    childGate.complete(
      _SubAgentNavigationAgent.sessions[_SubAgentNavigationAgent
          .childThread
          .id]!,
    );
    await _waitUntil(
      () =>
          codexAgent.completedResumeCount(
            _SubAgentNavigationAgent.childThread.id,
          ) ==
          1,
    );
    await _drainAsyncWork();

    expect(harness.controller.state.activeAgent, AgentKind.openCode);
    expect(harness.controller.state.activeThread?.id, destinationThreadId);
    expect(harness.controller.state.timeline, equals(destinationTimeline));
  });

  test('drops a child resume that completes after disconnect', () async {
    final harness = await _createSubAgentHarness();
    final childGate = harness.agent.gateNextResume(
      _SubAgentNavigationAgent.childThread.id,
    );
    harness.controller.openSubAgentThread(
      _SubAgentNavigationAgent.childThread.id,
      'Worker',
    );
    await _waitUntil(
      () =>
          harness.controller.state.activeThread?.id ==
              _SubAgentNavigationAgent.childThread.id &&
          harness.controller.state.loading,
    );

    await harness.controller.disconnectProfile(harness.profile.id);
    expect(harness.controller.state.screen, AppScreen.servers);
    expect(
      harness.controller.state.connectionStates[harness.profile.id]?.phase,
      ConnectionPhase.disconnected,
    );
    final destinationTimeline = harness.controller.state.timeline;
    final destinationThreadId = harness.controller.state.activeThread?.id;

    childGate.complete(
      _SubAgentNavigationAgent.sessions[_SubAgentNavigationAgent
          .childThread
          .id]!,
    );
    await _waitUntil(
      () =>
          harness.agent.completedResumeCount(
            _SubAgentNavigationAgent.childThread.id,
          ) ==
          1,
    );
    await _drainAsyncWork();

    expect(harness.controller.state.screen, AppScreen.servers);
    expect(harness.controller.state.activeThread?.id, destinationThreadId);
    expect(harness.controller.state.timeline, equals(destinationTimeline));
  });

  test(
    'isolates approval requests by thread when a late request arrives',
    () async {
      final agent = _ApprovalAgent();
      final harness = await _createSubAgentHarness(agent: agent);
      final rootId = _SubAgentNavigationAgent.rootThread.id;
      final childId = _SubAgentNavigationAgent.childThread.id;

      agent.emitApproval(requestId: 'root-1', threadId: rootId);
      await _waitUntil(
        () => harness.controller.state.approvalQueue
            .map((prompt) => prompt.requestId)
            .contains('root-1'),
      );

      harness.controller.openThread(_SubAgentNavigationAgent.childThread);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == childId &&
            !harness.controller.state.loading,
      );
      expect(harness.controller.state.approvalQueue, isEmpty);

      // This request belongs to the parent, but it arrives while the child is
      // visible.  It must stay queued without changing the child UI.
      agent.emitApproval(requestId: 'root-2', threadId: rootId);
      await _drainAsyncWork();
      expect(harness.controller.state.activeThread?.id, childId);
      expect(harness.controller.state.approvalQueue, isEmpty);

      agent.emitApproval(requestId: 'child-1', threadId: childId);
      await _waitUntil(
        () => harness.controller.state.approvalQueue
            .map((prompt) => prompt.requestId)
            .contains('child-1'),
      );
      expect(
        harness.controller.state.approvalQueue.map(
          (prompt) => prompt.requestId,
        ),
        ['child-1'],
      );

      harness.controller.openThread(_SubAgentNavigationAgent.rootThread);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == rootId &&
            !harness.controller.state.loading,
      );
      expect(
        harness.controller.state.approvalQueue.map(
          (prompt) => prompt.requestId,
        ),
        ['root-1', 'root-2'],
      );
    },
  );

  test(
    'answering an approval removes only the matching thread request',
    () async {
      final agent = _ApprovalAgent();
      final harness = await _createSubAgentHarness(agent: agent);
      final rootId = _SubAgentNavigationAgent.rootThread.id;
      final childId = _SubAgentNavigationAgent.childThread.id;

      agent.emitApproval(requestId: 'shared', threadId: rootId);
      await _waitUntil(() => harness.controller.state.approval != null);
      harness.controller.openThread(_SubAgentNavigationAgent.childThread);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == childId &&
            !harness.controller.state.loading,
      );
      agent.emitApproval(requestId: 'shared', threadId: childId);
      await _waitUntil(
        () => harness.controller.state.approvalQueue
            .map((prompt) => prompt.requestId)
            .contains('shared'),
      );

      harness.controller.openThread(_SubAgentNavigationAgent.rootThread);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == rootId &&
            !harness.controller.state.loading,
      );
      await harness.controller.answerApproval(true);
      await _waitUntil(() => agent.answeredPrompts.length == 1);

      expect(agent.answeredPrompts.single.threadId, rootId);
      expect(harness.controller.state.approvalQueue, isEmpty);

      harness.controller.openThread(_SubAgentNavigationAgent.childThread);
      await _waitUntil(
        () =>
            harness.controller.state.activeThread?.id == childId &&
            !harness.controller.state.loading,
      );
      expect(
        harness.controller.state.approvalQueue.map((prompt) => prompt.threadId),
        [childId],
      );
    },
  );
}

Future<void> _waitUntilInitialized(AppController controller) async {
  while (controller.state.loading) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<void> _waitUntil(bool Function() condition) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail('condition was not met');
}

Future<void> _drainAsyncWork() async {
  for (var attempt = 0; attempt < 10; attempt++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void _expectNoProfileData(StoredProfiles stored, String profileId) {
  final prefix = '$profileId\u0000';
  expect(
    stored.composerDrafts.keys.where((key) => key.startsWith(prefix)),
    isEmpty,
  );
  expect(
    stored.threadModelPreferences.keys.where((key) => key.startsWith(prefix)),
    isEmpty,
  );
  expect(
    stored.completedTurnTimings.keys.where((key) => key.startsWith(prefix)),
    isEmpty,
  );
}
