import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as paths;

import '../domain/models.dart';
import '../platform/diagnostic_logger.dart' show sanitizeDiagnosticText;
import '../platform/diagnostic_timing.dart';
import '../ssh/ssh_server_client.dart';
import 'codex_global_settings.dart';
import 'codex_host_capabilities.dart';
import 'codex_metrics_asset.dart';
import 'codex_model_catalog.dart';
import 'codex_protocol.dart';
import 'provider_transport_notice.dart';
import 'remote_agent_client.dart';
import 'remote_bootstrap.dart';
import 'remote_install_error.dart';
import 'resume_notification_buffer.dart';

/// The small part of an SSH exec session used by the JSONL adapter.
///
/// Keeping this boundary separate from [SSHSession] makes teardown and stream
/// ordering testable without opening a real socket.
abstract interface class CodexSession {
  Stream<Uint8List> get stdout;
  Stream<Uint8List> get stderr;
  Future<void> get done;

  void write(Uint8List data);

  /// Immediately stops the channel and its local upload stream.
  void terminate();
}

typedef CodexSessionOpener =
    Future<CodexSession> Function(RemoteServerClient host, String command);

typedef CodexDedicatedHostFactory = RemoteServerClient Function();

final class _SshCodexSession implements CodexSession {
  _SshCodexSession(this._session);

  final SSHSession _session;

  @override
  Stream<Uint8List> get stdout => _session.stdout;

  @override
  Stream<Uint8List> get stderr => _session.stderr;

  @override
  Future<void> get done => _session.done;

  @override
  void write(Uint8List data) => _session.write(data);

  @override
  void terminate() {
    // A graceful SSHSession.close() waits for the remote peer and can send
    // EOF after the host transport has already gone away. Destruction is the
    // same teardown used by SSHClient.close() and is idempotent.
    try {
      _session.channel.destroy();
    } catch (_) {
      try {
        _session.close();
      } catch (_) {}
    }
  }
}

final class _RemoteProcessCodexSession implements CodexSession {
  _RemoteProcessCodexSession(this._session);

  final RemoteServerProcessSession _session;

  @override
  Stream<Uint8List> get stdout => _session.stdout;

  @override
  Stream<Uint8List> get stderr => _session.stderr;

  @override
  Future<void> get done => _session.done;

  @override
  void write(Uint8List data) => _session.write(data);

  @override
  void terminate() => _session.terminate();
}

final class _WebSocketCodexSession implements CodexSession {
  _WebSocketCodexSession(this._channel, this._webSocketKey) {
    _subscription = _channel.stream.listen(
      _consume,
      onError: _fail,
      onDone: _finish,
      cancelOnError: true,
    );
    unawaited(_channel.done.then<void>((_) => _finish(), onError: _fail));
  }

  static const _acceptSalt = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
  static const _maxFrameBytes = 16 * 1024 * 1024;

  final SSHSocket _channel;
  final String _webSocketKey;
  final StreamController<Uint8List> _stdout = StreamController<Uint8List>();
  final StreamController<Uint8List> _stderr = StreamController<Uint8List>();
  final Completer<void> _ready = Completer<void>();
  final Completer<void> _done = Completer<void>();
  final Random _random = Random.secure();
  final List<int> _buffer = <int>[];
  final BytesBuilder _fragment = BytesBuilder(copy: false);
  StreamSubscription<Uint8List>? _subscription;
  int? _fragmentOpcode;
  int _fragmentLength = 0;
  bool _handshakeComplete = false;
  bool _terminated = false;

  Future<void> get ready => _ready.future;

  @override
  Stream<Uint8List> get stdout => _stdout.stream;

  @override
  Stream<Uint8List> get stderr => _stderr.stream;

  @override
  Future<void> get done => _done.future;

  @override
  void write(Uint8List data) {
    if (_terminated || !_handshakeComplete) {
      throw StateError('Codex WebSocket 尚未连接');
    }
    final text = utf8.decode(data).trim();
    if (text.isEmpty) return;
    _sendFrame(0x1, utf8.encode(text));
  }

  @override
  void terminate() {
    if (_terminated) return;
    _terminated = true;
    try {
      _channel.destroy();
    } catch (_) {}
    unawaited(_subscription?.cancel());
    _closeControllers();
    if (!_ready.isCompleted) {
      _ready.completeError(StateError('Codex WebSocket 已关闭'));
    }
    if (!_done.isCompleted) _done.complete();
  }

  void _consume(Uint8List chunk) {
    if (_terminated || chunk.isEmpty) return;
    _buffer.addAll(chunk);
    try {
      if (!_handshakeComplete && !_consumeHandshake()) return;
      _consumeFrames();
    } catch (error, stack) {
      _fail(error, stack);
    }
  }

  bool _consumeHandshake() {
    final headerEnd = _indexOfHeaderEnd(_buffer);
    if (headerEnd < 0) {
      if (_buffer.length > 32 * 1024) {
        throw StateError('Codex WebSocket 握手响应过大');
      }
      return false;
    }
    final header = latin1.decode(_buffer.sublist(0, headerEnd));
    _buffer.removeRange(0, headerEnd + 4);
    final lines = header.split('\r\n');
    if (lines.isEmpty ||
        !RegExp(r'^HTTP/1\.[01] 101(?:\s|$)').hasMatch(lines[0])) {
      throw StateError('Codex WebSocket 握手失败：${lines.firstOrNull ?? '空响应'}');
    }
    final headers = <String, String>{};
    for (final line in lines.skip(1)) {
      final separator = line.indexOf(':');
      if (separator <= 0) continue;
      headers[line.substring(0, separator).trim().toLowerCase()] = line
          .substring(separator + 1)
          .trim();
    }
    final expected = base64.encode(
      sha1.convert(utf8.encode('$_webSocketKey$_acceptSalt')).bytes,
    );
    if (headers['sec-websocket-accept'] != expected) {
      throw StateError('Codex WebSocket 握手校验失败');
    }
    _handshakeComplete = true;
    if (!_ready.isCompleted) _ready.complete();
    return true;
  }

  void _consumeFrames() {
    while (_buffer.length >= 2) {
      final first = _buffer[0];
      final second = _buffer[1];
      if ((first & 0x70) != 0) throw StateError('不支持的 WebSocket 扩展帧');
      final finished = (first & 0x80) != 0;
      final opcode = first & 0x0f;
      final masked = (second & 0x80) != 0;
      var payloadLength = second & 0x7f;
      var offset = 2;
      if (payloadLength == 126) {
        if (_buffer.length < 4) return;
        payloadLength = (_buffer[2] << 8) | _buffer[3];
        offset = 4;
      } else if (payloadLength == 127) {
        if (_buffer.length < 10) return;
        var length = 0;
        for (var index = 2; index < 10; index++) {
          length = (length << 8) | _buffer[index];
        }
        payloadLength = length;
        offset = 10;
      }
      if (payloadLength > _maxFrameBytes) {
        throw StateError('Codex WebSocket 消息过大');
      }
      final maskBytes = masked ? 4 : 0;
      if (_buffer.length < offset + maskBytes + payloadLength) return;
      List<int>? mask;
      if (masked) {
        mask = _buffer.sublist(offset, offset + 4);
        offset += 4;
      }
      final payload = Uint8List.fromList(
        _buffer.sublist(offset, offset + payloadLength),
      );
      _buffer.removeRange(0, offset + payloadLength);
      if (mask != null) {
        for (var index = 0; index < payload.length; index++) {
          payload[index] ^= mask[index % 4];
        }
      }
      _handleFrame(opcode, finished, payload);
      if (_terminated) return;
    }
  }

  void _handleFrame(int opcode, bool finished, Uint8List payload) {
    if (opcode >= 0x8 && (!finished || payload.length > 125)) {
      throw StateError('无效的 WebSocket 控制帧');
    }
    switch (opcode) {
      case 0x0:
        if (_fragmentOpcode == null) throw StateError('意外的 WebSocket 延续帧');
        _fragmentLength += payload.length;
        if (_fragmentLength > _maxFrameBytes) {
          throw StateError('Codex WebSocket 分片消息过大');
        }
        _fragment.add(payload);
        if (finished) {
          final fragmentOpcode = _fragmentOpcode!;
          _fragmentOpcode = null;
          _fragmentLength = 0;
          final message = _fragment.takeBytes();
          if (fragmentOpcode != 0x1) {
            throw StateError('Codex WebSocket 返回了二进制消息');
          }
          _emitText(message);
        }
      case 0x1:
        if (_fragmentOpcode != null) throw StateError('WebSocket 分片尚未结束');
        if (finished) {
          _emitText(payload);
        } else {
          _fragmentOpcode = opcode;
          _fragmentLength = payload.length;
          _fragment.add(payload);
        }
      case 0x2:
        throw StateError('Codex WebSocket 返回了二进制消息');
      case 0x8:
        if (!_terminated) _sendFrame(0x8, payload);
        _finish();
      case 0x9:
        _sendFrame(0xA, payload);
      case 0xA:
        break;
      default:
        throw StateError('未知的 WebSocket 帧类型：$opcode');
    }
  }

  void _emitText(List<int> payload) {
    final text = utf8.decode(payload);
    if (!_stdout.isClosed) {
      _stdout.add(Uint8List.fromList(utf8.encode('$text\n')));
    }
  }

  void _sendFrame(int opcode, List<int> payload) {
    if (_terminated) return;
    final bytes = BytesBuilder(copy: false);
    bytes.addByte(0x80 | opcode);
    final length = payload.length;
    if (length <= 125) {
      bytes.addByte(0x80 | length);
    } else if (length <= 0xffff) {
      bytes.add(<int>[0x80 | 126, length >> 8, length & 0xff]);
    } else {
      bytes.addByte(0x80 | 127);
      for (var shift = 56; shift >= 0; shift -= 8) {
        bytes.addByte((length >> shift) & 0xff);
      }
    }
    final mask = List<int>.generate(4, (_) => _random.nextInt(256));
    bytes.add(mask);
    bytes.add(
      List<int>.generate(
        length,
        (index) => payload[index] ^ mask[index % mask.length],
        growable: false,
      ),
    );
    _channel.sink.add(bytes.takeBytes());
  }

  void _fail(Object error, [StackTrace? stack]) {
    if (_terminated) return;
    if (!_ready.isCompleted) {
      _ready.completeError(error, stack ?? StackTrace.current);
    } else if (!_stdout.isClosed) {
      _stdout.addError(error, stack ?? StackTrace.current);
    }
    terminate();
  }

  void _finish() {
    if (_terminated) return;
    _terminated = true;
    try {
      _channel.destroy();
    } catch (_) {}
    unawaited(_subscription?.cancel());
    _closeControllers();
    if (!_ready.isCompleted) {
      _ready.completeError(StateError('Codex WebSocket 握手前已关闭'));
    }
    if (!_done.isCompleted) _done.complete();
  }

  void _closeControllers() {
    if (!_stdout.isClosed) unawaited(_stdout.close());
    if (!_stderr.isClosed) unawaited(_stderr.close());
  }
}

int _indexOfHeaderEnd(List<int> bytes) {
  for (var index = 0; index + 3 < bytes.length; index++) {
    if (bytes[index] == 13 &&
        bytes[index + 1] == 10 &&
        bytes[index + 2] == 13 &&
        bytes[index + 3] == 10) {
      return index;
    }
  }
  return -1;
}

final class CodexResponseTooLargeException implements Exception {
  const CodexResponseTooLargeException(this.message, {this.id});

  final String message;
  final CodexRequestId? id;

  @override
  String toString() => message;
}

/// The Codex app-server adapter. It uses one no-PTY SSH exec channel and
/// speaks newline-delimited JSON on stdin/stdout; stderr is diagnostics only.
class CodexAgentClient
    implements
        RemoteAgentClient,
        RemoteAgentThreadPaginationClient,
        RemoteAgentThreadCountClient,
        RemoteAgentThreadInspectionClient,
        RemoteAgentThreadMetadataClient,
        RemoteAgentHistoryDetailsClient,
        RemoteAgentTurnClient,
        RemoteAgentSteerClient,
        RemoteAgentThreadCreateClient,
        RemoteAgentThreadRepairClient,
        RemoteAgentOriginalRepairClient,
        RemoteAgentThreadForkClient,
        RemoteAgentThreadRevertClient,
        RemoteAgentApprovalClient,
        RemoteAgentThreadMutationClient,
        RemoteAgentTitleClient,
        RemoteAgentGlobalSettingsClient,
        RemoteAgentNativeModelClient,
        RemoteAgentApiModelClient,
        RemoteAgentRuntimeClient,
        RemoteAgentGenerationClient,
        RemoteAgentThreadReuseClient,
        RemoteAgentKeepAliveClient,
        RemoteAgentIndependentConnectionClient,
        RemoteAgentDurableSessionClient {
  CodexAgentClient({
    this.clientVersion = '1.8.0',
    this.requestTimeout = const Duration(seconds: 120),
    this.threadRequestTimeout = const Duration(seconds: 180),
    this.maxLineChars = 8 * 1024 * 1024,
    this.useDurableTransport = false,
    this.metricsRelayLoader,
    CodexSessionOpener? sessionOpener,
    this.dedicatedHostFactory,
    AgentKind processAgent = AgentKind.codex,
  }) : _sessionOpener =
           sessionOpener ??
           ((host, command) => _openSession(host, command, processAgent)),
       _usesDefaultSessionOpener = sessionOpener == null;

  static const _stderrLineLimit = 8 * 1024;
  static const _oversizedPrefixLimit = 64 * 1024;
  static const _goalReadTimeout = Duration(seconds: 6);

  // Thread-local overrides enable questions without a developer banner. Keep the
  // server user's config, permission policy and collaboration mode unchanged.
  // OpenCode shares this transport but must never receive Codex-specific settings.
  Map<String, Object?>? get _questionConfig => kind == AgentKind.codex
      ? const {
          'features.default_mode_request_user_input': true,
          'suppress_unstable_features_warning': true,
        }
      : null;

  final String clientVersion;
  final Duration requestTimeout;
  final Duration threadRequestTimeout;
  final int maxLineChars;

  /// Keep the default on the legacy SSH stdio path. It is the transport used
  /// by the old Android client and is required for reliable collaboration
  /// turns on hosts where the detached socket path is unavailable.
  final bool useDurableTransport;
  final Future<String> Function()? metricsRelayLoader;
  final CodexSessionOpener _sessionOpener;
  final bool _usesDefaultSessionOpener;
  final CodexDedicatedHostFactory? dedicatedHostFactory;

  final CodexProtocolSession _protocol = CodexProtocolSession();
  final Map<CodexRequestId, Completer<CodexRpcResponse>> _pending = {};
  final Map<CodexRequestId, CodexServerRequest> _serverRequests = {};
  final StreamController<RemoteAgentEvent> _eventController =
      StreamController<RemoteAgentEvent>.broadcast(sync: true);

  CodexSession? _session;
  StreamSubscription<String>? _stdoutSubscription;
  StreamSubscription<String>? _stderrSubscription;
  CodexProtocolGeneration? _scope;
  Future<void> _writeTail = Future<void>.value();
  Future<void>? _keepAliveRequest;
  bool _closed = false;
  bool _connected = false;
  bool _lossEmitted = false;
  RemoteServerClient? _dedicatedHost;
  RemoteServerClient? _settingsHost;
  ServerProfile? _connectedProfile;
  String _stdoutBuffer = '';
  String _oversizedStdoutPrefix = '';
  bool _discardStdoutLine = false;
  String _stderrBuffer = '';
  bool _discardStderrLine = false;
  String? _durableStopCommand;
  bool _connectedHostIsLocal = false;
  String? _modelProvider;
  Set<String> _bundledModelIds = const {};
  final Map<String, int> _subAgentCreatedAtByThread = <String, int>{};
  final Map<String, ApprovalMode> _reusableThreads = {};
  bool? _itemHistorySupported;
  bool _indexedThreadListSupported = false;
  bool _nativeForkAtTurn = false;
  bool _revertUnavailable = false;
  final Set<String> _unsupportedItemHistoryThreads = {};

  Future<AgentSession?> _openItemHistory(
    String threadId, {
    bool readOnly = false,
    bool externallyOwned = false,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    if (kind != AgentKind.codex ||
        _itemHistorySupported == false ||
        _unsupportedItemHistoryThreads.contains(threadId)) {
      return null;
    }
    final scope = _requireScope();
    try {
      final response =
          await _startTiming(
            readOnly ? 'agent_read_items' : 'agent_resume_items',
            _connectedProfile,
            threadId: threadId,
            generation: scope.value,
          ).run(
            () => _request(
              scope.request(
                'codexRemote/history/open',
                params: {
                  'threadId': threadId,
                  'readOnly': readOnly,
                  if (!readOnly) 'approvalPolicy': approvalMode.approvalPolicy,
                  if (!readOnly && _questionConfig != null)
                    'config': _questionConfig,
                },
              ),
              timeout: threadRequestTimeout,
            ),
          );
      if (!scope.isCurrent) throw StateError('历史请求已失效');
      final result = _sessionFromResponse(
        response,
        itemsView: 'items',
        externallyOwned: externallyOwned,
      );
      _itemHistorySupported = true;
      return result;
    } on CodexRpcException catch (error) {
      // Custom/durable/older runtimes can lack the projection relay. Never
      // hide ownership failures or silently treat arbitrary read errors as an
      // empty successful page.
      if (error.code == -32096) return null;
      final message = error.message.toLowerCase();
      if ((error.code == -32601 && message.contains('thread/items/list')) ||
          message.contains('item pagination is not supported')) {
        if (scope.isCurrent) {
          if (_unsupportedItemHistoryThreads.length >= 32) {
            _unsupportedItemHistoryThreads.remove(
              _unsupportedItemHistoryThreads.first,
            );
          }
          _unsupportedItemHistoryThreads.add(threadId);
        }
        return null;
      }
      if (error.code != -32601) {
        rethrow;
      }
      if (scope.isCurrent) _itemHistorySupported = false;
      return null;
    }
  }

  @override
  Future<AgentHistoryDetails> readHistoryItem({
    required String threadId,
    required String turnId,
    required String itemId,
  }) async {
    final scope = _requireScope();
    final buffer = ResumeNotificationBuffer(
      threadId: threadId,
      generation: scope.value,
    );
    final subscription = events.listen((event) {
      if (event is! RemoteAgentNotification) return;
      final params = event.message.params;
      final item = params['item'];
      if (params['itemId'] == itemId || (item is Map && item['id'] == itemId)) {
        buffer.offer(event.message);
      }
    });
    try {
      final response = await _request(
        scope.request(
          'codexRemote/history/item',
          params: {'threadId': threadId, 'turnId': turnId, 'itemId': itemId},
        ),
        timeout: threadRequestTimeout,
      );
      if (!scope.isCurrent || buffer.overflowed) throw StateError('详情已变化，请重试');
      final page = CodexPayloadParser.parseTurnsPage(response.resultOrThrow());
      final timeline = page.timeline;
      return AgentHistoryDetails(
        timeline,
        possiblyClipped: page.possiblyClipped,
        notifications: buffer.drain(
          timeline,
          snapshotSequence: response.sequence,
        ),
      );
    } finally {
      await subscription.cancel();
    }
  }

  int _reuseRevision = 0;
  int _workRevision = 0;

  @override
  bool canReuseThread(String threadId, ApprovalMode approvalMode) =>
      kind == AgentKind.codex &&
      isConnected &&
      !_lossEmitted &&
      currentGeneration != null &&
      _reusableThreads[threadId] == approvalMode;

  @override
  AgentKind get kind => AgentKind.codex;

  @override
  AgentCapabilities get capabilities => AgentCapabilities.codex;

  @override
  bool get supportsForkAtTurn =>
      kind == AgentKind.codex && isConnected && _nativeForkAtTurn;

  @override
  bool get supportsOriginalRepair {
    final command = _connectedProfile?.remoteCommand;
    if (kind != AgentKind.codex ||
        !isConnected ||
        _lossEmitted ||
        currentGeneration == null ||
        useDurableTransport ||
        _session is _WebSocketCodexSession) {
      return false;
    }
    // Windows starts a private stdio process directly, ignoring the SSH command.
    if (_connectedHostIsLocal) return _session is _RemoteProcessCodexSession;
    return command != null &&
        supportsCodexMetricsRelay(command) &&
        RegExp(
          r'''(?:^|\s)app-server(?:\s+(?:--stdio|--listen(?:\s+|=)(?:stdio://|'stdio://'|"stdio://")))?$''',
        ).hasMatch(command.trim());
  }

  @override
  bool get supportsRevertAtTurn =>
      kind == AgentKind.codex && isConnected && !_revertUnavailable;

  // Unknown fields may be silently ignored by older app servers. Gate the
  // mutation on the actual initialize handshake, not the configured install
  // target or the version of the client in the trailing parentheses.
  static bool _supportsPointFork(Object? userAgent) {
    if (userAgent is! String) return false;
    final parts = RegExp(
      r'^[^/\s]+/(\d+)\.(\d+)\.(\d+)(?:\s|$)',
    ).firstMatch(userAgent);
    if (parts == null) return false;
    final major = int.tryParse(parts[1]!) ?? -1;
    final minor = int.tryParse(parts[2]!) ?? -1;
    final patch = int.tryParse(parts[3]!) ?? -1;
    // 0.153.3 is the oldest locally verified stable schema with lastTurnId.
    return major > 0 ||
        major == 0 && (minor > 153 || minor == 153 && patch >= 3);
  }

  @override
  bool get isConnected => _connected && _session != null;

  @override
  int? get currentGeneration {
    final scope = _scope;
    return scope?.isCurrent == true ? scope!.value : null;
  }

  @override
  bool get usesIndependentConnection =>
      dedicatedHostFactory != null && !_connectedHostIsLocal;

  @override
  Stream<RemoteAgentEvent> get events => _eventController.stream;

  @override
  Future<AgentRuntimeInspection> inspectRuntime(
    ServerProfile profile,
    RemoteServerClient host,
  ) async {
    if (host is RemoteServerCodexRuntimeClient) {
      return (host as RemoteServerCodexRuntimeClient).inspectCodexRuntime(
        profile,
      );
    }
    final scriptHost = host is RemoteServerScriptClient
        ? host as RemoteServerScriptClient
        : throw UnsupportedError('当前 SSH 客户端不支持安全执行探测脚本');
    final output = await scriptHost.runShellScript(
      RemoteBootstrap.probeScript,
      timeout: const Duration(seconds: 30),
      maxOutputBytes: 64 * 1024,
    );
    return RemoteBootstrap.parseProbe(
      output,
      expectedVersion: profile.codexVersion.trim().isEmpty
          ? pinnedCodexVersion
          : profile.codexVersion.trim(),
    );
  }

  @override
  Future<void> installRuntime(
    ServerProfile profile,
    RemoteServerClient host, {
    required void Function(RemoteInstallProgress progress) onProgress,
  }) async {
    if (host is RemoteServerCodexRuntimeClient) {
      return (host as RemoteServerCodexRuntimeClient).installCodexRuntime(
        profile,
        onProgress: onProgress,
      );
    }
    final scriptHost = host is RemoteServerStreamingScriptClient
        ? host as RemoteServerStreamingScriptClient
        : throw UnsupportedError('当前 SSH 客户端不支持流式执行安装脚本');
    await scriptHost.runStreamingShellScript(
      RemoteBootstrap.installScript(
        codexVersion: profile.codexVersion.trim().isEmpty
            ? pinnedCodexVersion
            : profile.codexVersion.trim(),
        proxyUrl: profile.proxyUrl,
      ),
      command: remoteInstallCommand,
      formatExitError: remoteInstallErrorFormatter(profile.proxyUrl),
      timeout: const Duration(minutes: 30),
      maxOutputBytes: 8 * 1024 * 1024,
      onStdoutLine: (line) {
        final progress = parseRemoteInstallProgressLine(line);
        if (progress != null) onProgress(progress);
      },
    );
  }

  @override
  Future<void> uninstallRuntime(
    ServerProfile profile,
    RemoteServerClient host,
  ) async {
    await disconnect();
    if (host is RemoteServerCodexRuntimeClient) {
      return (host as RemoteServerCodexRuntimeClient).uninstallCodexRuntime(
        profile,
      );
    }
    final scriptHost = host is RemoteServerScriptClient
        ? host as RemoteServerScriptClient
        : throw UnsupportedError('当前 SSH 客户端不支持安全执行卸载脚本');
    await scriptHost.runShellScript(
      RemoteBootstrap.uninstallScript,
      timeout: const Duration(minutes: 1),
      maxOutputBytes: 64 * 1024,
    );
  }

  @override
  Future<void> connect(ServerProfile profile, RemoteServerClient host) async {
    if (_closed) throw StateError('${kind.label} 通道已经关闭');
    await _startTiming('agent_previous_disconnect', profile).run(disconnect);
    _connectedHostIsLocal = host is LocalRemoteServerClient;

    var sessionHost = host;
    RemoteServerClient? dedicatedHost;
    final dedicatedHostFactory = this.dedicatedHostFactory;
    if (dedicatedHostFactory != null && host is! LocalRemoteServerClient) {
      dedicatedHost = dedicatedHostFactory();
      try {
        await _startTiming(
          'agent_ssh_connect',
          profile,
        ).run(() => dedicatedHost!.connect(profile));
      } catch (_) {
        dedicatedHost.close();
        rethrow;
      }
      _dedicatedHost = dedicatedHost;
      sessionHost = dedicatedHost;
    }

    final scope = _protocol.beginGeneration();
    var command = buildSessionCommand(profile);
    if (kind == AgentKind.codex &&
        !useDurableTransport &&
        sessionHost is! LocalRemoteServerClient &&
        (_usesDefaultSessionOpener || metricsRelayLoader != null) &&
        supportsCodexMetricsRelay(profile.remoteCommand)) {
      final timing = _startTiming(
        'agent_metrics_asset',
        profile,
        generation: scope.value,
      );
      try {
        final source = await (metricsRelayLoader ?? CodexMetricsAsset.load)();
        if (source.trim().isNotEmpty) {
          command = buildCodexAppServerCommand(profile, metricsSource: source);
        }
        timing.finish(
          status: source.trim().isEmpty
              ? TimingStatus.skipped
              : TimingStatus.success,
        );
      } catch (error) {
        timing.fail(error);
        // Optional statistics must never prevent a normal Agent connection.
      }
    }
    late CodexSession session;
    final sessionTiming = _startTiming(
      'agent_session_open',
      profile,
      generation: scope.value,
    );
    try {
      if (useDurableTransport &&
          _usesDefaultSessionOpener &&
          sessionHost is! LocalRemoteServerClient &&
          supportsDurableCodexAppServer(profile.remoteCommand)) {
        try {
          final durable = buildDurableCodexAppServerCommands(profile);
          session = await _openDurableSession(sessionHost, durable);
          _durableStopCommand = durable.stopCommand;
          _emitDiagnostic(
            '${kind.label} durable_transport=unix_socket state=reused_or_started',
            isTransport: true,
          );
        } catch (error) {
          final durable = buildDurableCodexAppServerCommands(profile);
          try {
            await sessionHost.run(
              durable.stopCommand,
              timeout: const Duration(seconds: 5),
              maxOutputBytes: 16 * 1024,
            );
          } catch (_) {}
          _durableStopCommand = null;
          _emitDiagnostic(
            '${kind.label} durable_transport=fallback_stdio detail=${_short(error)}',
            isTransport: true,
          );
          session = await _sessionOpener(sessionHost, command);
        }
      } else {
        _durableStopCommand = null;
        session = await _sessionOpener(sessionHost, command);
      }
      sessionTiming.finish();
    } catch (error) {
      sessionTiming.fail(error);
      _protocol.invalidateGeneration();
      await _disconnectDedicatedHost();
      rethrow;
    }
    _scope = scope;
    _session = session;
    _connected = false;
    _serverRequests.clear();
    _lossEmitted = false;
    _stdoutBuffer = '';
    _oversizedStdoutPrefix = '';
    _stderrBuffer = '';
    _discardStdoutLine = false;
    _discardStderrLine = false;
    _listen(session, scope, profile.workspace.trim(), dedicatedHost);

    try {
      await _startTiming(
        'agent_initialize',
        profile,
        generation: scope.value,
      ).run(() async {
        final initialize = await _request(
          scope.initialize(clientVersion: clientVersion),
          timeout: requestTimeout,
        );
        final initialized = initialize.resultOrThrow();
        if (kind == AgentKind.codex && initialized is Map) {
          _bundledModelIds = codexBundledModelIds(
            initialized['codexRemoteBundledModelIds'],
          );
        }
        _nativeForkAtTurn =
            kind == AgentKind.codex &&
            initialized is Map &&
            _supportsPointFork(initialized['userAgent']);
        _indexedThreadListSupported =
            kind == AgentKind.codex &&
            initialized is Map &&
            initialized['codexRemoteThreadListVersion'] == 1;
        _itemHistorySupported =
            kind == AgentKind.codex &&
            initialized is Map &&
            initialized['codexRemoteHistoryVersion'] == 1;
        await _write(scope.initialized().encodeLine());
      });
      _connected = true;
      // Settings and runtime operations remain on the host transport. The
      // dedicated connection is reserved for the long-lived Agent channel.
      _settingsHost = host;
      _connectedProfile = profile;
      if (kind == AgentKind.codex) {
        await _loadModelProviderBestEffort(profile);
      }
    } catch (_) {
      await disconnect();
      rethrow;
    }
  }

  /// Adapters may isolate their launcher from Codex-specific environment files.
  String buildSessionCommand(ServerProfile profile) =>
      buildCodexAppServerCommand(profile);

  /// Stops a durable remote app-server only for an explicit user disconnect.
  /// Transport-loss recovery calls [disconnect] directly and deliberately
  /// leaves the Unix-socket server running so an in-flight turn can continue.
  @override
  Future<void> stopDurableRemoteSession() async {
    final command = _durableStopCommand;
    final host = _settingsHost;
    _durableStopCommand = null;
    if (command == null || host == null || !host.isConnected) return;
    try {
      await host.run(
        command,
        timeout: const Duration(seconds: 8),
        maxOutputBytes: 16 * 1024,
      );
    } catch (_) {
      // Explicit local disconnect must still complete if the remote cleanup
      // races a network loss or the daemon has already exited.
    }
  }

  @override
  bool isNativeModel(String modelId) =>
      kind != AgentKind.codex || isNativeCodexModel(modelId, _bundledModelIds);

  @override
  Future<List<AgentModel>> listModels() async {
    final scope = _requireScope();
    final models = <String, AgentModel>{};
    final cursors = <String>{};
    final elapsed = Stopwatch()..start();
    String? cursor;
    for (var page = 0; page < 20; page++) {
      if (!scope.isCurrent) throw StateError('模型目录请求已失效');
      final remaining = requestTimeout - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException('模型目录加载超时', requestTimeout);
      }
      final response = await _request(
        scope.request(
          'model/list',
          params: <String, Object?>{
            'limit': 100,
            'includeHidden': true,
            // Native 0.169 uses its effective provider by default. A provider
            // read from global settings may differ from workspace/-c overrides.
            'cursor': ?cursor,
          },
        ),
        timeout: remaining,
      );
      if (!scope.isCurrent) throw StateError('模型目录请求已失效');
      final result = response.resultOrThrow();
      for (final model in CodexPayloadParser.parseModels(result)) {
        models[model.id] = model;
      }
      final next = result is Map ? result['nextCursor'] : null;
      if (next == null || next == '') {
        if (kind == AgentKind.codex) {
          final native = nativeCodexModels(models.values, _bundledModelIds);
          _emitDiagnostic(
            'model_catalog source=${_bundledModelIds.isEmpty ? 'reference' : 'bundled'} '
            'received=${models.length} native=${native.length} '
            'withEffort=${native.where((m) => m.efforts.isNotEmpty).length} '
            'persistent=${native.where((m) => m.efforts.contains('persistent')).length}',
            isTransport: true,
          );
          return native;
        }
        return models.values.toList(growable: false);
      }
      if (next is! String || !cursors.add(next)) {
        throw StateError('模型目录分页游标无效');
      }
      cursor = next;
    }
    throw StateError('模型目录超过分页上限');
  }

  @override
  Future<AgentThreadPage> listThreads({String? searchTerm}) async {
    return listThreadsPage(searchTerm: searchTerm);
  }

  @override
  Future<AgentThreadPage> listThreadsPage({
    String? searchTerm,
    String? cursor,
  }) async {
    final scope = _requireScope();
    final response = await _request(
      scope.threadList(
        // Native Codex prepares each thread before returning the page. Bound
        // that work so a large history does not delay the first visible rows.
        limit: 10,
        useStateDbOnly: _indexedThreadListSupported,
        searchTerm: searchTerm,
        cursor: cursor,
        modelProviders: _modelProvider == null
            ? null
            : <String>[_modelProvider!],
      ),
      timeout: threadRequestTimeout,
    );
    final result = response.resultOrThrow();
    final page = CodexPayloadParser.parseThreadList(result);
    return AgentThreadPage(
      threads: page.threads,
      nextCursor: page.nextCursor,
      previousCursor: page.backwardsCursor,
      totalCount: page.totalCount,
    );
  }

  @override
  Future<int?> countThreads({String? searchTerm}) async {
    if (!_indexedThreadListSupported) return null;
    final scope = _requireScope();
    final response = await _request(
      scope.request(
        'codexRemote/threads/count',
        params: <String, Object?>{
          if (searchTerm?.trim().isNotEmpty ?? false)
            'searchTerm': searchTerm!.trim(),
          if (_modelProvider != null)
            'modelProviders': <String>[_modelProvider!],
        },
      ),
      timeout: const Duration(seconds: 30),
    );
    final result = response.resultOrThrow();
    final total = result is Map ? result['totalCount'] : null;
    return total is int && total >= 0 ? total : null;
  }

  @override
  Future<AgentSession> resumeThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    final scope = _requireScope();
    _reusableThreads.remove(threadId);
    final reuseRevision = _reuseRevision;
    try {
      final projected = await _openItemHistory(
        threadId,
        approvalMode: approvalMode,
      );
      if (projected != null) {
        if (scope.isCurrent &&
            isConnected &&
            reuseRevision == _reuseRevision &&
            projected.thread.id == threadId &&
            !projected.thread.isExternallyOwned) {
          if (_reusableThreads.length >= 32) {
            _reusableThreads.remove(_reusableThreads.keys.first);
          }
          _reusableThreads[threadId] = approvalMode;
        }
        return projected;
      }
    } on CodexRpcException catch (error) {
      if (!isCodexThreadOwnershipError(error, threadId: threadId)) rethrow;
      try {
        return await _readThread(threadId, externallyOwned: true);
      } catch (readError) {
        throw CodexThreadOwnedException(
          threadId: threadId,
          ownershipError: error,
          readError: readError,
        );
      }
    }
    final attempts = <({String itemsView, int limit})>[
      // A turn can contain many tool calls. Fetch only the newest complete
      // turn for first paint; the returned cursor keeps older turns available.
      (itemsView: 'full', limit: 1),
      (itemsView: 'summary', limit: 1),
      (itemsView: 'notLoaded', limit: 1),
    ];
    for (var index = 0; index < attempts.length; index += 1) {
      final attempt = attempts[index];
      try {
        final session =
            await _startTiming(
              attempt.itemsView == 'notLoaded'
                  ? 'agent_resume_not_loaded'
                  : 'agent_resume_${attempt.itemsView}',
              _connectedProfile,
              threadId: threadId,
              generation: scope.value,
            ).run(() async {
              final response = await _request(
                scope.threadResume(
                  threadId: threadId,
                  approvalMode: approvalMode,
                  itemsView: attempt.itemsView,
                  limit: attempt.limit,
                  config: _questionConfig,
                ),
                timeout: threadRequestTimeout,
              );
              return _sessionFromResponse(
                response,
                itemsView: attempt.itemsView,
              );
            });
        if (scope.isCurrent &&
            isConnected &&
            reuseRevision == _reuseRevision &&
            session.thread.id == threadId &&
            !session.thread.isExternallyOwned &&
            attempt.itemsView == 'full') {
          if (_reusableThreads.length >= 32) {
            _reusableThreads.remove(_reusableThreads.keys.first);
          }
          _reusableThreads[threadId] = approvalMode;
        }
        return session;
      } on CodexResponseTooLargeException {
        if (index == attempts.length - 1) rethrow;
      } on CodexRpcException catch (error) {
        if (kind != AgentKind.codex ||
            !isCodexThreadOwnershipError(error, threadId: threadId)) {
          rethrow;
        }
        try {
          return await _readThread(threadId, externallyOwned: true);
        } catch (readError) {
          throw CodexThreadOwnedException(
            threadId: threadId,
            ownershipError: error,
            readError: readError,
          );
        }
      }
    }
    throw StateError('无法恢复会话历史');
  }

  @override
  Future<AgentSession> readThread(String threadId) => _readThread(threadId);

  Future<Map<String, Object?>> _readThreadHeader(String threadId) async {
    final scope = _requireScope();
    return _startTiming(
      'agent_read_metadata',
      _connectedProfile,
      threadId: threadId,
      generation: scope.value,
    ).run(() async {
      final response = await _request(
        scope.request(
          'thread/read',
          params: {'threadId': threadId, 'includeTurns': false},
        ),
        timeout: threadRequestTimeout,
      );
      final result = response.resultOrThrow();
      if (!scope.isCurrent || result is! Map || result['thread'] is! Map) {
        throw StateError('会话元数据无效');
      }
      return Map<String, Object?>.from(result['thread'] as Map)
        ..remove('turns');
    });
  }

  @override
  Future<AgentThread> readThreadMetadata(String threadId) async {
    final thread = CodexPayloadParser.parseThread(
      await _readThreadHeader(threadId),
    );
    if (thread == null || thread.id != threadId) throw StateError('会话标识不匹配');
    return thread;
  }

  @override
  Future<AgentSession> resumeCachedThread(
    AgentSession snapshot, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
  }) async {
    final threadId = snapshot.thread.id;
    final scope = _requireScope();
    final revision = _reuseRevision;
    try {
      // Recheck the native writer every time, without downloading turn bodies
      // already maintained by this connection's live subscription.
      final checked =
          await _startTiming(
            'agent_resume_metadata',
            _connectedProfile,
            threadId: threadId,
            generation: scope.value,
          ).run(() async {
            final response = await _request(
              scope.request(
                'thread/resume',
                params: {
                  'threadId': threadId,
                  'approvalPolicy': approvalMode.approvalPolicy,
                  'excludeTurns': true,
                  if (_questionConfig != null) 'config': _questionConfig,
                },
              ),
              timeout: threadRequestTimeout,
            );
            return _sessionFromResponse(response, itemsView: 'cached');
          });
      final metadataChanged =
          checked.thread.id != threadId ||
          (checked.thread.modelProvider.isNotEmpty &&
              snapshot.thread.modelProvider.isNotEmpty &&
              checked.thread.modelProvider != snapshot.thread.modelProvider) ||
          (checked.thread.updatedAt > 0 &&
              snapshot.thread.updatedAt > 0 &&
              checked.thread.updatedAt != snapshot.thread.updatedAt);
      if (!scope.isCurrent || revision != _reuseRevision || metadataChanged) {
        return resumeThread(threadId, approvalMode: approvalMode);
      }
      final active = const {
        'active',
        'running',
        'working',
        'inProgress',
      }.contains(checked.thread.status);
      return AgentSession(
        thread: checked.thread.copyWith(
          activeTurnId: active
              ? checked.thread.activeTurnId ?? snapshot.thread.activeTurnId
              : null,
        ),
        timeline: snapshot.timeline,
        nextTurnsCursor: snapshot.nextTurnsCursor,
        tokenUsage: snapshot.tokenUsage,
        itemsView: 'cached',
        activeTurnStartedAtMillis: active
            ? snapshot.activeTurnStartedAtMillis
            : null,
        // This snapshot predates the small verification request. Replay every
        // event buffered since it began, even those preceding the response.
        responseSequence: -1,
      );
    } on CodexRpcException catch (error) {
      if (!isCodexThreadOwnershipError(error, threadId: threadId)) {
        return resumeThread(threadId, approvalMode: approvalMode);
      }
      try {
        return await _readThread(threadId, externallyOwned: true);
      } catch (readError) {
        throw CodexThreadOwnedException(
          threadId: threadId,
          ownershipError: error,
          readError: readError,
        );
      }
    }
  }

  Future<AgentSession> _readThread(
    String threadId, {
    bool externallyOwned = false,
  }) async {
    final scope = _requireScope();
    if (threadId.trim().isEmpty) {
      throw ArgumentError.value(threadId, 'threadId');
    }
    final projected = await _openItemHistory(
      threadId,
      readOnly: true,
      externallyOwned: externallyOwned,
    );
    if (projected != null) return projected;
    // Read metadata and the latest bounded page. Loading a child must neither
    // resume its runtime nor download thousands of inherited parent turns.
    final thread = await _readThreadHeader(threadId);
    const attempts = [
      (view: 'full', limit: 1),
      (view: 'summary', limit: 1),
      (view: 'notLoaded', limit: 1),
    ];
    for (var index = 0; index < attempts.length; index++) {
      final attempt = attempts[index];
      try {
        return await _startTiming(
          attempt.view == 'notLoaded'
              ? 'agent_read_not_loaded'
              : 'agent_read_${attempt.view}',
          _connectedProfile,
          threadId: threadId,
          generation: scope.value,
        ).run(() async {
          final page = await _request(
            scope.request(
              'thread/turns/list',
              params: {
                'threadId': threadId,
                'limit': attempt.limit,
                'sortDirection': 'desc',
                'itemsView': attempt.view,
              },
            ),
            timeout: threadRequestTimeout,
          );
          return _sessionFromResponse(
            page,
            itemsView: attempt.view,
            payload: {
              'thread': thread,
              'initialTurnsPage': page.resultOrThrow(),
            },
            externallyOwned: externallyOwned,
          );
        });
      } on CodexResponseTooLargeException {
        if (index == attempts.length - 1) rethrow;
      } on CodexRpcException catch (error) {
        if (error.code != -32601) rethrow;
        return _startTiming(
          'agent_read_legacy',
          _connectedProfile,
          threadId: threadId,
          generation: scope.value,
        ).run(() async {
          final legacy = await _request(
            scope.request(
              'thread/read',
              params: {'threadId': threadId, 'includeTurns': true},
            ),
            timeout: threadRequestTimeout,
          );
          return _sessionFromResponse(legacy, externallyOwned: externallyOwned);
        });
      }
    }
    throw StateError('无法读取子会话历史');
  }

  AgentSession _sessionFromResponse(
    CodexRpcResponse resolvedResponse, {
    String itemsView = 'full',
    Object? payload,
    bool externallyOwned = false,
  }) {
    if (_scope?.isCurrent != true ||
        resolvedResponse.generation != _scope!.value) {
      throw StateError('${kind.label} 会话读取请求已失效');
    }
    final snapshot = CodexPayloadParser.parseResumedThread(
      payload ?? resolvedResponse.resultOrThrow(),
      itemProjection: itemsView == 'items',
    );
    if (snapshot == null) throw StateError('${kind.label} 返回的会话内容无效');
    if (snapshot.thread.source == 'subAgent') {
      _subAgentCreatedAtByThread.remove(snapshot.thread.id);
      _subAgentCreatedAtByThread[snapshot.thread.id] =
          snapshot.thread.createdAt;
      while (_subAgentCreatedAtByThread.length > 128) {
        _subAgentCreatedAtByThread.remove(
          _subAgentCreatedAtByThread.keys.first,
        );
      }
    }
    return AgentSession(
      thread: snapshot.thread.copyWith(isExternallyOwned: externallyOwned),
      timeline: snapshot.timeline,
      nextTurnsCursor: _nonEmpty(snapshot.nextTurnsCursor),
      tokenUsage: snapshot.tokenUsage,
      responseSequence: resolvedResponse.sequence,
      activeTurnStartedAtMillis: snapshot.activeTurnStartedAtMillis,
      turnIds: snapshot.turnIds,
      itemsView: itemsView,
      possiblyClipped: snapshot.possiblyClipped,
    );
  }

  @override
  Future<AgentTurnsPage> loadOlderTurns({
    required String threadId,
    required String cursor,
    int? subAgentCreatedAt,
  }) async {
    final scope = _requireScope();
    if (cursor.startsWith('mobile-items-v1:')) {
      final response = await _request(
        scope.request(
          'codexRemote/history/page',
          params: {'threadId': threadId, 'cursor': cursor},
        ),
        timeout: threadRequestTimeout,
      );
      if (!scope.isCurrent) throw StateError('历史请求已失效');
      final page = CodexPayloadParser.parseTurnsPage(
        response.resultOrThrow(),
        itemProjection: true,
        subAgentCreatedAt:
            subAgentCreatedAt ?? _subAgentCreatedAtByThread[threadId],
        subAgentThreadId:
            subAgentCreatedAt != null ||
                _subAgentCreatedAtByThread.containsKey(threadId)
            ? threadId
            : null,
      );
      return AgentTurnsPage(
        timeline: page.timeline,
        nextCursor: _nonEmpty(page.nextCursor),
        turnIds: page.turnIds,
        itemsView: 'items',
        possiblyClipped: page.possiblyClipped,
      );
    }
    final attempts = <({String itemsView, int limit})>[
      (itemsView: 'full', limit: 4),
      (itemsView: 'full', limit: 1),
      (itemsView: 'summary', limit: 1),
      (itemsView: 'notLoaded', limit: 1),
    ];
    CodexRpcResponse? response;
    var itemsView = 'full';
    for (var index = 0; index < attempts.length; index += 1) {
      final attempt = attempts[index];
      try {
        response = await _request(
          scope.threadTurnsList(
            threadId: threadId,
            cursor: cursor,
            itemsView: attempt.itemsView,
            limit: attempt.limit,
          ),
          timeout: threadRequestTimeout,
        );
        itemsView = attempt.itemsView;
        break;
      } on CodexResponseTooLargeException {
        if (index == attempts.length - 1) rethrow;
      }
    }
    final resolvedResponse = response!;
    final page = CodexPayloadParser.parseTurnsPage(
      resolvedResponse.resultOrThrow(),
      subAgentCreatedAt:
          subAgentCreatedAt ?? _subAgentCreatedAtByThread[threadId],
      subAgentThreadId:
          subAgentCreatedAt != null ||
              _subAgentCreatedAtByThread.containsKey(threadId)
          ? threadId
          : null,
    );
    return AgentTurnsPage(
      timeline: page.timeline,
      nextCursor: _nonEmpty(page.nextCursor),
      turnIds: page.turnIds,
      itemsView: itemsView,
      possiblyClipped: page.possiblyClipped,
    );
  }

  Future<Object?> _historyEditRequest(
    CodexProtocolGeneration scope,
    CodexRpcRequest request,
  ) async {
    const unsupported = '当前 Codex 不支持按回合编辑历史消息，请升级服务器上的 Codex';
    if (!scope.isCurrent || !supportsRevertAtTurn) {
      throw UnsupportedError(unsupported);
    }
    final response = await _request(request, timeout: threadRequestTimeout);
    if (!scope.isCurrent) throw StateError('Codex 历史编辑请求已失效');
    if (response.error?.code == -32601) {
      _revertUnavailable = true;
      throw UnsupportedError(unsupported);
    }
    return response.resultOrThrow();
  }

  @override
  Future<TimelineEntry> firstUserMessageAtTurn({
    required String threadId,
    required String turnId,
  }) async {
    final scope = _requireScope();
    // A cached page can begin halfway through a turn. Read from its native
    // start, without fetching the rest of a long conversation or tool output.
    String? cursor;
    final seen = <String>{};
    var limit = 4;
    for (var page = 0; page < 8; page++) {
      final Object? result;
      try {
        result = await _historyEditRequest(
          scope,
          scope.threadTurnItems(
            threadId: threadId,
            turnId: turnId,
            cursor: cursor,
            limit: limit,
          ),
        );
      } on CodexResponseTooLargeException {
        if (limit == 1) rethrow;
        limit = 1;
        continue;
      }
      if (result is! Map) break;
      final data = result['data'];
      if (data is! List || data.isEmpty || data.length > limit) break;
      for (final record in data) {
        if (record is! Map ||
            record['turnId'] != turnId ||
            (record['threadId'] != null && record['threadId'] != threadId)) {
          throw StateError('原消息所属回合已变化，请重新打开会话');
        }
        final item = record['item'];
        if (item is! Map<String, Object?> || item['type'] is! String) {
          throw StateError('无法确认原始消息顺序');
        }
        if (item['type'] == 'userMessage') {
          return CodexPayloadParser.parseEditableUserMessage(
            item,
            turnId: turnId,
          );
        }
      }
      final next = result['nextCursor'];
      if (next is! String || next.isEmpty || !seen.add(next)) break;
      cursor = next;
    }
    throw StateError('无法确认本回合首条用户消息，请重新打开会话');
  }

  @override
  Future<AgentThread> revertAtTurn({
    required String threadId,
    required String turnId,
  }) async {
    final scope = _requireScope();
    final request = scope.threadRevert(
      threadId: threadId,
      beforeTurnId: turnId,
    );
    _reuseRevision++;
    _reusableThreads.remove(threadId);
    // This operation is never retried or converted to a turn count. The
    // returned turns list is empty even when earlier history is retained.
    final result = await _historyEditRequest(scope, request);
    final raw = result is Map ? result['thread'] : null;
    final thread = raw is Map<String, Object?> && raw['id'] == threadId
        ? CodexPayloadParser.parseThread(raw)
        : null;
    if (thread == null || thread.id != threadId) {
      throw StateError('无法确认回退后的会话，请重新打开会话');
    }
    return thread;
  }

  @override
  Future<AgentThread> forkAtTurn({
    required String threadId,
    required String turnId,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
  }) async {
    if (!supportsForkAtTurn) {
      throw UnsupportedError('无法确认当前 Codex 支持从指定回合分支，请升级运行时后重试');
    }
    final scope = _requireScope();
    final response = await _request(
      scope.threadFork(
        threadId: threadId,
        lastTurnId: turnId,
        approvalMode: approvalMode,
        sandbox: sandbox,
        config: _questionConfig,
      ),
      timeout: threadRequestTimeout,
    );
    if (!scope.isCurrent) throw StateError('Codex 分支请求已失效');
    final result = response.resultOrThrow();
    final thread = result is Map ? result['thread'] : null;
    final fork = thread is Map<String, Object?>
        ? CodexPayloadParser.parseThread(thread)
        : null;
    if (fork == null || fork.id == threadId) {
      throw StateError('Codex 没有返回独立的分支会话');
    }
    return fork;
  }

  @override
  Future<AgentSession> startThread({
    String? cwd,
    String? model,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
  }) => _startThread(
    cwd: cwd,
    model: model,
    approvalMode: approvalMode,
    sandbox: sandbox,
  );

  Future<AgentSession> _startThread({
    required String? cwd,
    required String? model,
    required ApprovalMode approvalMode,
    required SandboxChoice? sandbox,
    String? repairSourceId,
  }) async {
    final scope = _requireScope();
    final response = await _request(
      scope.threadStart(
        cwd: cwd,
        model: model,
        approvalMode: approvalMode,
        sandbox: sandbox,
        config: _questionConfig,
      ),
      timeout: threadRequestTimeout,
    );
    final result = response.resultOrThrow();
    final snapshot = CodexPayloadParser.parseThreadPayload(result);
    if (snapshot == null) throw StateError('${kind.label} 返回的新会话内容无效');
    if (repairSourceId != null) {
      // A permissive history parser can skip malformed turns. Check the
      // original thread/start envelope too before writing anything to it.
      final raw = result is Map ? result['thread'] : null;
      final thread = snapshot.thread;
      if (raw is! Map ||
          raw['id'] != thread.id ||
          thread.id.trim().isEmpty ||
          thread.id != thread.id.trim() ||
          thread.id.toLowerCase() == repairSourceId.toLowerCase() ||
          raw['sessionId'] == repairSourceId ||
          raw['forkedFromId'] != null ||
          raw['parentThreadId'] != null ||
          raw['attachedToThreadId'] != null ||
          raw['ephemeral'] == true ||
          raw['canAcceptDirectInput'] == false ||
          (raw['turns'] != null &&
              (raw['turns'] is! List || (raw['turns'] as List).isNotEmpty)) ||
          thread.preview.isNotEmpty ||
          thread.source == 'subAgent' ||
          thread.status != 'idle' ||
          thread.activeTurnId != null ||
          (thread.cwd.isNotEmpty && thread.cwd != cwd)) {
        throw StateError('无法确认 Codex 创建了独立的空白会话，已取消导入');
      }
    }
    return AgentSession(
      thread: snapshot.thread,
      timeline: snapshot.timeline,
      tokenUsage: snapshot.tokenUsage,
    );
  }

  @override
  Future<({String path, String cwd})> inspectRepairThread(
    String threadId,
  ) async {
    if (!supportsOriginalRepair ||
        threadId.isEmpty ||
        threadId.trim() != threadId) {
      throw StateError('当前连接或会话不支持原会话修复');
    }
    final scope = _requireScope();
    final revision = _workRevision;
    final invalid = StateError('无法确认 Codex 会话状态，请刷新后重试');
    final busy = StateError('此 Codex 连接还有任务或待处理请求，请等待结束后重试');

    void checkConnection() {
      if (!scope.isCurrent || !supportsOriginalRepair) {
        throw StateError('Codex 连接已更换，请重新检查原会话');
      }
      if (_serverRequests.isNotEmpty || revision != _workRevision) throw busy;
    }

    Future<Map> read(String method, Map<String, Object?> params) async {
      checkConnection();
      final CodexRpcResponse response;
      try {
        response = await _request(
          scope.request(method, params: params),
          timeout: threadRequestTimeout,
        );
      } catch (_) {
        throw invalid;
      }
      checkConnection();
      final result = response.result;
      if (response.isError || result is! Map) throw invalid;
      return result;
    }

    // Restarting this stdio server also detaches conversations not visible
    // in the current UI. Require a complete, unambiguous loaded set.
    final ids = <String>{};
    final cursors = <String>{};
    String? cursor;
    do {
      final page = await read('thread/loaded/list', {
        'limit': 100,
        'cursor': ?cursor,
      });
      final data = page['data'];
      final next = page['nextCursor'];
      if (data is! List || !page.containsKey('nextCursor')) throw invalid;
      for (final id in data) {
        if (id is! String || id.isEmpty || id.trim() != id || !ids.add(id)) {
          throw invalid;
        }
      }
      if (ids.length > 1024) throw invalid;
      if (next == null) break;
      if (next is! String ||
          next.isEmpty ||
          data.isEmpty ||
          !cursors.add(next)) {
        throw invalid;
      }
      cursor = next;
    } while (true);
    if (!ids.remove(threadId)) throw StateError('请先重新打开原会话，再进行修复');

    Future<Map<String, Object?>> checkIdle(String id) async {
      final result = await read('thread/read', {
        'threadId': id,
        'includeTurns': false,
      });
      final thread = result['thread'];
      if (thread is! Map<String, Object?> || thread['id'] != id) throw invalid;
      final status = thread['status'];
      final turns = thread['turns'];
      if (status is! Map ||
          turns != null && (turns is! List || turns.isNotEmpty)) {
        throw invalid;
      }
      if (status['type'] == 'active' ||
          thread['activeTurnId'] != null ||
          thread['active_turn_id'] != null) {
        throw busy;
      }
      if (status['type'] == 'systemError') {
        // 0.171 retains this status after previous_response_not_found.
        // Verify the latest turn is terminal without fetching its contents.
        final recent = await read('thread/turns/list', {
          'threadId': id,
          'limit': 1,
          'sortDirection': 'desc',
          'itemsView': 'notLoaded',
        });
        final data = recent['data'];
        if (data is! List || data.length != 1) throw invalid;
        final last = data.single;
        if (last is! Map || last['status'] != 'failed') throw invalid;
      } else if (status['type'] != 'idle') {
        throw invalid;
      }
      return thread;
    }

    // Limit concurrent metadata requests, then check the target last.
    final others = ids.toList();
    for (var i = 0; i < others.length; i += 8) {
      await Future.wait(others.skip(i).take(8).map(checkIdle));
    }
    final thread = await checkIdle(threadId);
    checkConnection();
    final path = thread['path'];
    final cwd = thread['cwd'];
    bool absolute(String value) =>
        paths.posix.isAbsolute(value) ||
        (_connectedHostIsLocal && paths.windows.isAbsolute(value));
    if (thread['ephemeral'] != false ||
        thread['canAcceptDirectInput'] != true ||
        thread['parentThreadId'] != null ||
        thread['attachedToThreadId'] != null ||
        CodexPayloadParser.threadSource(thread) == 'subAgent' ||
        path is! String ||
        !absolute(path) ||
        !path.endsWith('-$threadId.jsonl') ||
        cwd is! String ||
        !absolute(cwd)) {
      throw StateError('仅支持可直接输入且已保存历史的 Codex 主会话');
    }
    return (path: path, cwd: cwd);
  }

  @override
  Future<AgentSession> createRepairedThread({
    required String sourceThreadId,
    required String cwd,
    required List<({bool assistant, String text})> messages,
    String? model,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
  }) async {
    if (kind != AgentKind.codex) throw UnsupportedError('仅 Codex 支持修复对话');
    final scope = _requireScope();
    void checkConnection() {
      if (!scope.isCurrent || !isConnected || _lossEmitted) {
        throw StateError('Codex 修复对话请求已失效');
      }
    }

    checkConnection();
    if (sourceThreadId.trim().isEmpty || cwd.trim().isEmpty) {
      throw ArgumentError('缺少原会话或工作目录');
    }
    if (messages.length > repairMaxMessages) {
      throw ArgumentError('修复对话最多导入 $repairMaxMessages 条消息');
    }
    final context = List.of(messages, growable: false);
    var length = 0;
    for (final message in context) {
      length += message.text.length;
      if (length > repairMaxTextChars) {
        throw ArgumentError('修复对话最多导入 $repairMaxTextChars 个字符');
      }
      if (message.text.trim().isEmpty) throw ArgumentError('导入消息不能为空');
    }
    final session = await _startThread(
      repairSourceId: sourceThreadId.trim(),
      cwd: cwd,
      model: model,
      approvalMode: approvalMode,
      sandbox: sandbox,
    );
    checkConnection();
    if (context.isEmpty) return session;
    // Atomic append to the new thread only. A timeout may mean that the
    // server already appended these messages, so never retry this RPC.
    final response = await _request(
      scope.threadInjectItems(threadId: session.thread.id, messages: context),
      timeout: threadRequestTimeout,
    );
    checkConnection();
    if (response.error?.code == -32601) {
      throw UnsupportedError('当前 Codex 不支持导入对话，请升级服务器上的 Codex');
    }
    // Provider errors can echo the submitted messages. Keep the original
    // text and response data out of exceptions and diagnostic logs.
    if (response.isError || response.result is! Map) {
      throw StateError('Codex 未确认导入对话，原会话未修改');
    }
    return session;
  }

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
    final scope = _requireScope();
    final response = await _request(
      scope.turnStart(
        threadId: threadId,
        text: text,
        attachments: attachments,
        model: model,
        effort: effort,
        subagentModel: subagentModel,
        approvalMode: approvalMode,
        sandbox: sandbox,
        cwd: cwd,
      ),
      timeout: requestTimeout,
    );
    final result = response.resultOrThrow();
    final root = result is Map ? result : const <String, Object?>{};
    final turn = root['turn'];
    final id = turn is Map ? turn['id'] : null;
    if (id is! String || id.trim().isEmpty) {
      throw StateError('${kind.label} turn/start 响应缺少 turn.id');
    }
    return id.trim();
  }

  @override
  Future<void> interruptTurn({
    required String threadId,
    required String turnId,
  }) async {
    final scope = _requireScope();
    final response = await _request(
      scope.turnInterrupt(threadId: threadId, turnId: turnId),
      timeout: requestTimeout,
    );
    response.resultOrThrow();
  }

  @override
  Future<void> steerTurn({
    required String threadId,
    required String turnId,
    required String text,
    List<PendingAttachment> attachments = const <PendingAttachment>[],
  }) async {
    final scope = _requireScope();
    final response = await _request(
      scope.turnSteer(
        threadId: threadId,
        turnId: turnId,
        text: text,
        attachments: attachments,
      ),
      timeout: requestTimeout,
    );
    response.resultOrThrow();
  }

  @override
  Future<void> answerApproval(
    ApprovalPrompt prompt, {
    required bool accept,
    Map<String, String> answers = const <String, String>{},
  }) async {
    final id = prompt.requestIdIsString
        ? CodexRequestId.string(prompt.requestId)
        : CodexRequestId.number(
            num.tryParse(prompt.requestId) ?? (throw StateError('审批请求编号无效')),
          );
    final scope = _requireScope();
    final request = _serverRequests[id];
    if (request == null || request.generation != scope.value) {
      throw StateError('审批请求已经失效');
    }
    final result = _approvalResult(
      request,
      prompt,
      accept: accept,
      answers: answers,
    );
    _serverRequests.remove(id);
    try {
      await _write(
        '${jsonEncode(<String, Object?>{'id': request.id.wireValue, 'result': result})}\n',
      );
    } catch (_) {
      if (scope.isCurrent) _serverRequests[id] = request;
      rethrow;
    }
  }

  @override
  Future<void> compactThread(String threadId) async {
    _reusableThreads.remove(threadId);
    final scope = _requireScope();
    final response = await _request(
      scope.threadCompactStart(threadId: threadId),
      timeout: threadRequestTimeout,
    );
    response.resultOrThrow();
  }

  @override
  Future<AgentSession> rollbackThread(
    String threadId, {
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    int turns = 1,
  }) async {
    _reusableThreads.remove(threadId);
    // The mutation response contains the bounded, post-rollback snapshot. The
    // approval mode is accepted by the adapter contract for parity with the
    // native client; the app-server rollback RPC itself only needs the id and
    // turn count.
    final _ = approvalMode;
    final scope = _requireScope();
    final response = await _request(
      scope.threadRollback(threadId: threadId, numTurns: turns),
      timeout: threadRequestTimeout,
    );
    final snapshot = CodexPayloadParser.parseResumedThread(
      response.resultOrThrow(),
    );
    if (snapshot == null) {
      throw StateError('${kind.label} 回退响应中的会话内容无效');
    }
    return AgentSession(
      thread: snapshot.thread,
      timeline: snapshot.timeline,
      nextTurnsCursor: _nonEmpty(snapshot.nextTurnsCursor),
      tokenUsage: snapshot.tokenUsage,
    );
  }

  @override
  Future<void> archiveThread(String threadId) async {
    _reusableThreads.remove(threadId);
    final scope = _requireScope();
    final response = await _request(
      scope.threadArchive(threadId: threadId),
      timeout: threadRequestTimeout,
    );
    response.resultOrThrow();
  }

  @override
  Future<void> setThreadName(String threadId, String name) async {
    final scope = _requireScope();
    final response = await _request(
      scope.threadNameSet(threadId: threadId, name: name),
      timeout: requestTimeout,
    );
    response.resultOrThrow();
  }

  @override
  Future<void> startReview(String threadId) async {
    final scope = _requireScope();
    final response = await _request(
      scope.reviewStart(threadId: threadId),
      timeout: threadRequestTimeout,
    );
    response.resultOrThrow();
  }

  @override
  Future<ThreadGoal?> getThreadGoal(String threadId) async {
    final scope = _requireScope();
    final response = await _request(
      scope.threadGoalGet(threadId: threadId),
      timeout: _goalReadTimeout,
    );
    final result = response.resultOrThrow();
    final root = result is Map ? result : const <String, Object?>{};
    return CodexPayloadParser.parseThreadGoal(
      root['goal'],
      fallbackThreadId: threadId,
    );
  }

  @override
  Future<ThreadGoal> setThreadGoal(
    String threadId, {
    String? objective,
    ThreadGoalStatus? status,
    int? tokenBudget,
  }) async {
    final scope = _requireScope();
    final response = await _request(
      scope.threadGoalSet(
        threadId: threadId,
        objective: objective,
        status: status,
        tokenBudget: tokenBudget,
      ),
      timeout: threadRequestTimeout,
    );
    final result = response.resultOrThrow();
    final root = result is Map ? result : const <String, Object?>{};
    final goal = CodexPayloadParser.parseThreadGoal(
      root['goal'],
      fallbackThreadId: threadId,
    );
    if (goal == null) {
      throw StateError('${kind.label} thread/goal/set 响应缺少 goal');
    }
    return goal;
  }

  @override
  Future<void> clearThreadGoal(String threadId) async {
    final scope = _requireScope();
    final response = await _request(
      scope.threadGoalClear(threadId: threadId),
      timeout: threadRequestTimeout,
    );
    response.resultOrThrow();
  }

  /// Sends one adapter-owned extension request over this connection's current
  /// JSONL generation. Extensions stay under `agent/*`; callers cannot write
  /// arbitrary protocol records or bypass pending-request cleanup.
  Future<Object?> requestAdapterExtension(
    String method, {
    Map<String, Object?> params = const <String, Object?>{},
    Duration? timeout,
  }) async {
    final normalizedMethod = method.trim();
    if (!normalizedMethod.startsWith('agent/') ||
        normalizedMethod.length > 160) {
      throw ArgumentError.value(
        method,
        'method',
        'Agent 扩展方法必须位于 agent/* 命名空间',
      );
    }
    final scope = _requireScope();
    final response = await _request(
      scope.request(normalizedMethod, params: params),
      timeout: timeout ?? requestTimeout,
    );
    return response.resultOrThrow();
  }

  @override
  Future<void> disconnect() async {
    _reuseRevision++;
    _reusableThreads.clear();
    _settingsHost = null;
    _connectedProfile = null;
    _modelProvider = null;
    _bundledModelIds = const {};
    _subAgentCreatedAtByThread.clear();
    _itemHistorySupported = null;
    _indexedThreadListSupported = false;
    _nativeForkAtTurn = false;
    _revertUnavailable = false;
    _unsupportedItemHistoryThreads.clear();
    _protocol.invalidateGeneration();
    _connected = false;
    _scope = null;
    _serverRequests.clear();
    _failPending(StateError('${kind.label} 通道已断开'));
    final session = _session;
    _session = null;
    await _cancelReaders();
    try {
      session?.terminate();
    } catch (_) {
      // A transport may already have closed while the host state propagated.
    }
    await _disconnectDedicatedHost();
    await session?.done.catchError((_) {});
  }

  Future<void> _loadModelProviderBestEffort(ServerProfile profile) async {
    final timing = _startTiming('agent_provider_settings', profile);
    try {
      final settings = await readGlobalSettings(
        profile,
      ).timeout(const Duration(seconds: 8));
      final provider = settings.modelProvider.trim();
      _modelProvider = provider.isEmpty ? 'openai' : provider;
      timing.finish();
    } catch (error) {
      timing.fail(error);
      // Older wrappers and lightweight test hosts may not expose the settings
      // script. Without a provider filter, the parser still retains the
      // server-provided identity and the list remains usable.
      _modelProvider = null;
      _emitDiagnostic(
        '${kind.label} provider_unavailable detail=${_short(error)}',
      );
    }
  }

  @override
  Future<void> keepAlive() {
    final host = _dedicatedHost;
    if (host == null ||
        host is! RemoteServerKeepAliveClient ||
        !host.isConnected) {
      return Future<void>.value();
    }
    final pending = _keepAliveRequest;
    if (pending != null) return pending;
    final keepAliveHost = host as RemoteServerKeepAliveClient;
    // Coordinate client-initiated JSONL writes with the SSH global request.
    // The host transport is separate, so metrics and file channels cannot
    // enter this queue.
    late final Future<void> request;
    final previous = _writeTail;
    request = previous
        .catchError((_) {})
        .then((_) => keepAliveHost.keepAlive())
        .whenComplete(() {
          if (identical(_keepAliveRequest, request)) {
            _keepAliveRequest = null;
          }
        });
    _writeTail = request;
    _keepAliveRequest = request;
    return request;
  }

  Future<void> _disconnectDedicatedHost() async {
    final host = _dedicatedHost;
    _dedicatedHost = null;
    if (host == null) return;
    try {
      await host.disconnect();
    } catch (_) {
      host.close();
    }
  }

  void _watchDedicatedHost(
    RemoteServerClient host,
    CodexProtocolGeneration scope,
    void Function(String message) onFailure,
  ) {
    unawaited(() async {
      try {
        await host.done;
        if (identical(_dedicatedHost, host) && scope.isCurrent) {
          _emitDiagnostic(
            '${kind.label} SSH transport_closed generation=${scope.value}',
            isTransport: true,
          );
        }
      } catch (error) {
        if (identical(_dedicatedHost, host) && scope.isCurrent) {
          final detail = _short(_safeConnectionDetail(error.toString()));
          onFailure(detail);
          _emitDiagnostic(
            '${kind.label} SSH transport_error generation=${scope.value} '
            'detail=$detail',
            isTransport: true,
          );
        }
      }
    }());
  }

  @override
  Future<AgentGlobalSettings> readGlobalSettings(ServerProfile profile) async {
    final connectedHost = _requireConnectedSettingsHost(profile);
    if (connectedHost is RemoteServerCodexSettingsClient) {
      return (connectedHost as RemoteServerCodexSettingsClient)
          .readCodexSettings(profile);
    }
    final host = _requireScriptSettingsHost(connectedHost);
    final output = await host.runShellScript(
      readCodexGlobalSettingsScript,
      timeout: const Duration(seconds: 30),
      maxOutputBytes: 64 * 1024,
    );
    return parseCodexGlobalSettings(output);
  }

  @override
  Future<String> generateThreadTitle(
    ServerProfile profile, {
    required String text,
    String? model,
  }) async {
    final settings = await readGlobalSettings(profile);
    return generateTitleUsingSettings(
      profile,
      settings: settings,
      text: text,
      model: model?.trim().isNotEmpty == true ? model!.trim() : settings.model,
      apiProtocol: ModelApiProtocol.responses,
    );
  }

  /// Kept in the adapter so credentials never enter controller/UI state.
  Future<String> generateTitleUsingSettings(
    ServerProfile profile, {
    required AgentGlobalSettings settings,
    required String text,
    required String model,
    required ModelApiProtocol apiProtocol,
  }) async {
    final connectedHost = _requireConnectedSettingsHost(profile);
    if (settings.apiKey.trim().isEmpty || model.trim().isEmpty) {
      throw StateError('当前登录方式未提供标题 API 配置');
    }
    if (connectedHost is RemoteServerModelTitleClient) {
      return (connectedHost as RemoteServerModelTitleClient).generateModelTitle(
        profile,
        settings: settings,
        text: text,
        model: model,
        apiProtocol: apiProtocol,
      );
    }
    final output = await _requireScriptSettingsHost(connectedHost)
        .runShellScript(
          buildGenerateThreadTitleScript(
            settings: settings,
            text: text,
            model: model,
            apiProtocol: apiProtocol,
          ),
          timeout: const Duration(seconds: 35),
          maxOutputBytes: codexConnectionTestMaxOutputBytes,
        );
    return parseGeneratedThreadTitle(output);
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
    final connectedHost = _requireConnectedSettingsHost(profile);
    if (connectedHost is RemoteServerCodexSettingsClient) {
      return (connectedHost as RemoteServerCodexSettingsClient)
          .writeCodexSettings(
            profile,
            baseUrl: baseUrl,
            apiKey: apiKey,
            proxyUrl: proxyUrl,
            defaultModel: defaultModel,
            defaultReasoningEffort: defaultReasoningEffort,
            websocketPolicy: websocketPolicy,
            preserveCurrentProvider: preserveCurrentProvider,
          );
    }
    final host = _requireScriptSettingsHost(connectedHost);
    final output = await host.runShellScript(
      buildWriteCodexGlobalSettingsScript(
        baseUrl: baseUrl,
        apiKey: apiKey,
        proxyUrl: proxyUrl,
        defaultModel: defaultModel,
        defaultReasoningEffort: defaultReasoningEffort,
        websocketPolicy: websocketPolicy,
      ),
      timeout: const Duration(seconds: 30),
      maxOutputBytes: 64 * 1024,
    );
    if (!output.split(RegExp(r'\r?\n')).contains('__CODEX_GLOBAL_UPDATED=1')) {
      throw StateError('${kind.label} 全局配置没有返回保存确认');
    }
  }

  @override
  Future<AgentConnectionTestResult> testGlobalSettings(
    ServerProfile profile, {
    required String baseUrl,
    required String apiKey,
    required String proxyUrl,
    required String testModel,
    ModelApiProtocol? apiProtocol,
  }) async {
    final connectedHost = _requireConnectedSettingsHost(profile);
    if (connectedHost is RemoteServerCodexSettingsClient) {
      return (connectedHost as RemoteServerCodexSettingsClient)
          .testCodexSettings(
            profile,
            baseUrl: baseUrl,
            apiKey: apiKey,
            proxyUrl: proxyUrl,
            testModel: testModel,
            apiProtocol: apiProtocol,
          );
    }
    final host = _requireScriptSettingsHost(connectedHost);
    final output = await host.runShellScript(
      buildTestCodexGlobalSettingsScript(
        baseUrl: baseUrl,
        apiKey: apiKey,
        proxyUrl: proxyUrl,
        testModel: testModel,
        apiProtocol: apiProtocol,
      ),
      timeout: const Duration(seconds: 55),
      maxOutputBytes: codexConnectionTestMaxOutputBytes,
    );
    return parseCodexConnectionTest(output);
  }

  @override
  Future<List<ApiModelOption>> fetchApiModels(
    ServerProfile profile, {
    required String baseUrl,
    required String apiKey,
    required String proxyUrl,
  }) async {
    final connectedHost = _requireConnectedSettingsHost(profile);
    if (connectedHost is RemoteServerCodexSettingsClient) {
      return (connectedHost as RemoteServerCodexSettingsClient)
          .fetchCodexApiModels(
            profile,
            baseUrl: baseUrl,
            apiKey: apiKey,
            proxyUrl: proxyUrl,
          );
    }
    final host = _requireScriptSettingsHost(connectedHost);
    final output = await host.runShellScript(
      buildFetchCodexApiModelsScript(
        baseUrl: baseUrl,
        apiKey: apiKey,
        proxyUrl: proxyUrl,
      ),
      timeout: const Duration(seconds: 45),
      maxOutputBytes: 512 * 1024,
    );
    return parseCodexApiModels(output);
  }

  RemoteServerClient _requireConnectedSettingsHost(ServerProfile profile) {
    final host = _settingsHost;
    final connectedProfile = _connectedProfile;
    if (!isConnected || host == null || connectedProfile == null) {
      throw StateError('${kind.label} 尚未连接');
    }
    if (!connectedProfile.hasSameConnectionIdentity(profile)) {
      throw StateError('${kind.label} 连接配置已更新');
    }
    return host;
  }

  RemoteServerScriptClient _requireScriptSettingsHost(
    RemoteServerClient host,
  ) => host is RemoteServerScriptClient
      ? host as RemoteServerScriptClient
      : throw UnsupportedError('当前 Host 不支持安全执行配置操作');

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(disconnect());
    unawaited(_eventController.close());
  }

  Future<CodexRpcResponse> _request(
    CodexRpcRequest request, {
    required Duration timeout,
  }) async {
    final scope = _scope;
    if (scope == null || !scope.isCurrent) {
      throw StateError('${kind.label} 通道尚未连接');
    }
    if (const {
      'turn/start',
      'turn/steer',
      'thread/compact/start',
    }.contains(request.method)) {
      _workRevision++;
    }
    final completer = Completer<CodexRpcResponse>();
    // Disconnect may fail the pending response while its write is queued.
    // Handle early errors even if the write itself fails before the await.
    completer.future.ignore();
    _pending[request.id] = completer;
    try {
      await _write(request.encodeLine());
      return await completer.future.timeout(
        timeout,
        onTimeout: () => throw TimeoutException(
          '${kind.label} 请求 ${request.method} 超时',
          timeout,
        ),
      );
    } finally {
      if (identical(_pending[request.id], completer)) {
        _pending.remove(request.id);
      }
    }
  }

  Future<void> _write(String line) {
    final session = _session;
    final scope = _scope;
    final previous = _writeTail;
    final next = previous.catchError((_) {}).then((_) async {
      if (session == null || scope == null || !scope.isCurrent) {
        throw StateError('${kind.label} 通道已断开');
      }
      session.write(Uint8List.fromList(utf8.encode(line)));
      // Do not call SSHSession.flush() here. dartssh2 implements flush by
      // binding the raw Socket sink to a stream; the channel upload loop can
      // concurrently add the packet and raises "StreamSink is bound".
    });
    _writeTail = next;
    return next;
  }

  void _listen(
    CodexSession session,
    CodexProtocolGeneration scope,
    String workspace,
    RemoteServerClient? dedicatedHost,
  ) {
    final decodedStdout = utf8.decoder.bind(session.stdout);
    final decodedStderr = const Utf8Decoder(
      allowMalformed: true,
    ).bind(session.stderr);
    final stderrDone = Completer<void>();
    String? startupCause;
    String? stdoutReadFailure;
    String? hostFailure;
    if (dedicatedHost != null) {
      _watchDedicatedHost(
        dedicatedHost,
        scope,
        (message) => hostFailure = message,
      );
    }
    bool current() => identical(_session, session) && scope.isCurrent;
    void recordStderrLine(String line) {
      _emitDiagnostic(line, isStderr: true);
      if (!_connected) {
        startupCause = _startupStderrCause(line, workspace) ?? startupCause;
      }
    }

    _stdoutSubscription = decodedStdout.listen(
      (chunk) => _consumeStdout(chunk, scope),
      onError: (Object error, StackTrace stack) {
        if (!current()) return;
        stdoutReadFailure = _short(_safeConnectionDetail(error.toString()));
        _emitDiagnostic('${kind.label} 标准输出读取失败：$stdoutReadFailure');
      },
    );
    _stderrSubscription = decodedStderr.listen(
      (chunk) {
        if (current()) _consumeStderr(chunk, recordStderrLine);
      },
      onDone: () {
        if (current() &&
            !_discardStderrLine &&
            _stderrBuffer.trim().isNotEmpty) {
          recordStderrLine(_stderrBuffer.trim());
          _stderrBuffer = '';
        }
        stderrDone.complete();
      },
      onError: (Object error, StackTrace stack) {
        _emitDiagnostic(
          '${kind.label} 诊断流读取失败：${_short(error)}',
          isStderr: true,
        );
      },
    );
    unawaited(() async {
      String? transportFailure;
      try {
        await session.done;
      } catch (error) {
        transportFailure = _short(_safeConnectionDetail(error.toString()));
      }
      if (!current()) return;
      final starting = !_connected;
      if (starting && transportFailure == null) {
        // SSH channel completion and the last decoded stderr chunk are
        // delivered independently. Bound the wait for transports without EOF.
        await stderrDone.future.timeout(
          const Duration(milliseconds: 150),
          onTimeout: () {},
        );
        if (!current()) return;
        if (!_discardStderrLine && _stderrBuffer.trim().isNotEmpty) {
          startupCause =
              _startupStderrCause(_stderrBuffer, workspace) ?? startupCause;
        }
      }
      final cause =
          hostFailure ??
          transportFailure ??
          stdoutReadFailure ??
          (starting ? startupCause : null);
      final exitCode = session is _SshCodexSession
          ? session._session.exitCode
          : null;
      final message = cause != null
          ? '${kind.label} ${starting ? '启动失败' : '连接已断开'}：$cause'
          : '${kind.label} 服务已退出${exitCode == null ? '' : '（退出码 $exitCode）'}';
      _connected = false;
      _failPending(StateError(message));
      _emitDiagnostic(message);
      _emitConnectionLost(message);
    }());
  }

  String? _startupStderrCause(String line, String workspace) {
    final safe = _safeConnectionDetail(line);
    if (workspace.isNotEmpty &&
        line.contains('cd:') &&
        line.contains(workspace)) {
      final path = _short(_safeConnectionDetail(workspace));
      if (line.contains('No such file or directory')) {
        return '工作目录「$path」不存在，请在设置中选择有效的工作目录。';
      }
      if (line.contains('Permission denied')) {
        return '没有权限进入工作目录「$path」，请检查目录权限或选择其他目录。';
      }
      if (line.contains("can't cd to") || line.contains('Not a directory')) {
        return '无法进入工作目录「$path」，请在设置中选择有效的工作目录。';
      }
    }
    // Known advisory messages are emitted even by healthy Codex servers.
    if (safe.contains('unrecognized configuration setting') ||
        safe.contains('could not find bubblewrap on PATH') ||
        safe.endsWith(' is ignored.')) {
      return null;
    }
    if (!_startupFailurePattern.hasMatch(safe)) return null;
    return _short(safe);
  }

  static final _startupFailurePattern = RegExp(
    r'(?:\berror\b|\bfatal\b|\bpanic(?:ked)?\b|failed|denied|not found|'
    r'no such file|not a directory|cannot |could not |refused|timed out|错误|失败|不存在|无权限)',
    caseSensitive: false,
  );

  String _safeConnectionDetail(String value) => sanitizeDiagnosticText(
    sanitizeAgentDiagnostic(value)
        .replaceAll(
          RegExp(r'(?:wss?|https?)://\S+', caseSensitive: false),
          '[远程地址]',
        )
        .replaceAllMapped(
          RegExp(
            r'''\b([a-z0-9_]*(?:API_KEY|TOKEN|PASSWORD|SECRET))\s*=\s*(?:"[^"]*"|'[^']*'|[^\s,;]+)''',
            caseSensitive: false,
          ),
          (m) => '${m[1]}=[REDACTED]',
        ),
  );

  void _consumeStdout(String chunk, CodexProtocolGeneration scope) {
    if (!scope.isCurrent) return;
    var remaining = chunk;
    while (true) {
      final newline = remaining.indexOf('\n');
      final segment = newline < 0 ? remaining : remaining.substring(0, newline);
      if (_discardStdoutLine) {
        if (newline < 0) return;
        _finishOversizedStdoutLine(scope);
        remaining = remaining.substring(newline + 1);
        if (remaining.isEmpty) return;
        continue;
      }

      if (_stdoutBuffer.length + segment.length > maxLineChars) {
        _oversizedStdoutPrefix = _boundedOversizedPrefix(
          _stdoutBuffer,
          segment,
        );
        _stdoutBuffer = '';
        _discardStdoutLine = true;
        if (newline < 0) return;
        _finishOversizedStdoutLine(scope);
        remaining = remaining.substring(newline + 1);
        if (remaining.isEmpty) return;
        continue;
      }

      _stdoutBuffer += segment;
      if (newline < 0) return;
      final line = _stdoutBuffer;
      _stdoutBuffer = '';
      remaining = remaining.substring(newline + 1);
      if (line.trim().isNotEmpty) {
        _handleInbound(scope, line);
      }
      if (remaining.isEmpty) return;
    }
  }

  String _boundedOversizedPrefix(String buffered, String segment) {
    if (buffered.length >= _oversizedPrefixLimit) {
      return buffered.substring(0, _oversizedPrefixLimit);
    }
    final remaining = _oversizedPrefixLimit - buffered.length;
    final suffix = segment.length <= remaining
        ? segment
        : segment.substring(0, remaining);
    return '$buffered$suffix';
  }

  void _finishOversizedStdoutLine(CodexProtocolGeneration scope) {
    final prefix = _oversizedStdoutPrefix.trimRight();
    _oversizedStdoutPrefix = '';
    _discardStdoutLine = false;
    final hint = inspectCodexJsonRpcEnvelopePrefix(prefix);
    final id = hint.id;
    if (id == null) {
      _reuseRevision++;
      _reusableThreads.clear();
      _emitDiagnostic('${kind.label} 返回了超过 8 MiB 的通知，已丢弃');
      return;
    }
    if (hint.hasMethod) {
      _emitDiagnostic('${kind.label} 服务端请求过大，已拒绝该请求以避免回合卡住');
      unawaited(_replyOversizedServerRequest(id));
      return;
    }
    final error = CodexResponseTooLargeException(
      '${kind.label} 响应超过移动端 8 MiB 限制，正在改用精简响应',
      id: id,
    );
    final pending = _pending[id];
    if (pending == null) {
      _emitDiagnostic('收到未匹配的超大 ${kind.label} 响应（id=${id.wireValue}）');
    } else if (!pending.isCompleted) {
      pending.completeError(error);
    }
    _emitDiagnostic(error.message);
  }

  Future<void> _replyOversizedServerRequest(CodexRequestId id) async {
    final response = <String, Object?>{
      'id': id.wireValue,
      'error': const <String, Object?>{
        'code': -32600,
        'message': 'Agent server request exceeded the mobile response limit',
      },
    };
    try {
      await _write('${jsonEncode(response)}\n');
    } catch (error) {
      _emitDiagnostic('无法拒绝超大 ${kind.label} 请求：${_short(error)}');
    }
  }

  void _consumeStderr(String chunk, void Function(String) onLine) {
    _stderrBuffer += chunk;
    while (true) {
      final newline = _stderrBuffer.indexOf('\n');
      if (newline < 0) {
        if (_stderrBuffer.length > _stderrLineLimit) {
          _stderrBuffer = '';
          _discardStderrLine = true;
        }
        return;
      }
      final line = _stderrBuffer.substring(0, newline);
      _stderrBuffer = _stderrBuffer.substring(newline + 1);
      if (_discardStderrLine || line.length > _stderrLineLimit) {
        _discardStderrLine = false;
        _emitDiagnostic('${kind.label} 诊断信息过长，已截断', isStderr: true);
      } else if (line.trim().isNotEmpty) {
        onLine(line.trim());
      }
    }
  }

  void _handleInbound(CodexProtocolGeneration scope, String line) {
    final message = scope.decodeLine(line);
    if (message == null) return;
    switch (message) {
      case CodexRpcResponse():
        if (message.error != null) {
          // An ownership/authorization or mutation failure can arrive on a
          // different RPC. Revalidate subscriptions before bypassing resume.
          _reuseRevision++;
          _reusableThreads.clear();
        }
        final pending = _pending[message.id];
        if (pending == null) {
          _emitDiagnostic(
            '收到未匹配的 ${kind.label} 响应（id=${message.id.wireValue}）',
          );
        } else if (!pending.isCompleted) {
          pending.complete(message);
        }
      case CodexRpcNotification():
        if (const {
          'turn/started',
          'thread/started',
          'thread/status/changed',
          'thread/closed',
        }.contains(message.method)) {
          _workRevision++;
        }
        final params = message.params;
        final threadObject = params['thread'];
        final threadId =
            params['threadId'] ??
            params['thread_id'] ??
            (threadObject is Map ? threadObject['id'] : null);
        final status = params['status'];
        final statusName = status is Map ? status['type'] : status;
        if (const {
              'thread/closed',
              'thread/archived',
              'thread/deleted',
              'thread/reverted',
              'thread/compacted',
            }.contains(message.method) ||
            (message.method == 'thread/status/changed' &&
                const {'notLoaded', 'systemError'}.contains(statusName))) {
          _reuseRevision++;
          _reusableThreads.remove(threadId);
        }
        final warning = message.params['message'];
        if (message.method == 'warning' &&
            warning is String &&
            isProviderWebSocketFallback(warning)) {
          _emitDiagnostic(warning, isStderr: true);
        }
        if (message.method == 'serverRequest/resolved') {
          final id = CodexRequestId.tryParse(message.params['requestId']);
          final pendingRequest = _serverRequests[id];
          if (pendingRequest != null &&
              pendingRequest.params['threadId'] == message.params['threadId']) {
            _serverRequests.remove(id);
          }
        }
        _emit(RemoteAgentNotification(message));
      case CodexServerRequest():
        if (_isApprovalRequest(message.method)) {
          if (_serverRequests.length >= 64) {
            _emitDiagnostic('待审批请求过多，新的请求已拒绝');
            unawaited(_replyUnknownRequest(message));
          } else {
            _serverRequests[message.id] = message;
            _emit(RemoteAgentServerRequest(message));
          }
        } else {
          _emit(RemoteAgentServerRequest(message));
          unawaited(_replyUnknownRequest(message));
        }
      case CodexParseError():
        _reuseRevision++;
        _reusableThreads.clear();
        _emitDiagnostic('${kind.label} 返回格式异常：${message.message}');
    }
  }

  Future<void> _replyUnknownRequest(CodexServerRequest request) async {
    final response = <String, Object?>{
      'id': request.id.wireValue,
      'error': <String, Object?>{
        'code': -32601,
        'message': 'Method not supported by mobile client',
      },
    };
    try {
      await _write('${jsonEncode(response)}\n');
    } catch (error) {
      _emitDiagnostic('无法回复 ${kind.label} 请求：${_short(error)}');
    }
  }

  CodexProtocolGeneration _requireScope() {
    final scope = _scope;
    if (!_connected || scope == null || !scope.isCurrent) {
      throw StateError('${kind.label} 尚未连接');
    }
    return scope;
  }

  Future<void> _cancelReaders() async {
    await _stdoutSubscription?.cancel();
    await _stderrSubscription?.cancel();
    _stdoutSubscription = null;
    _stderrSubscription = null;
  }

  void _failPending(Object error) {
    for (final pending in _pending.values) {
      if (!pending.isCompleted) pending.completeError(error);
    }
    _pending.clear();
  }

  void _emit(RemoteAgentEvent event) {
    if (!_eventController.isClosed) _eventController.add(event);
  }

  void _emitDiagnostic(
    String message, {
    bool isStderr = false,
    bool isTransport = false,
  }) {
    final sanitized = isStderr || isTransport
        ? _safeConnectionDetail(message)
        : sanitizeAgentDiagnostic(message);
    if (sanitized.isEmpty) return;
    _emit(
      RemoteAgentDiagnostic(
        _short(sanitized),
        isStderr: isStderr,
        isTransport: isTransport,
      ),
    );
  }

  DiagnosticTiming _startTiming(
    String stage,
    ServerProfile? profile, {
    String? threadId,
    int? generation,
  }) => DiagnosticTiming.start(
    stage: stage,
    profileId: profile?.id,
    agent: kind.name,
    threadId: threadId,
    generation: generation ?? _protocol.currentGeneration,
    log: (message) => _emitDiagnostic(message, isTransport: true),
  );

  void _emitConnectionLost(String message) {
    _reuseRevision++;
    _reusableThreads.clear();
    if (_lossEmitted) return;
    _lossEmitted = true;
    _emit(RemoteAgentConnectionLost(message));
  }

  String _short(Object value) {
    final text = value.toString().trim();
    if (text.length <= 240) return text;
    return '${text.substring(0, 240)}…';
  }
}

String sanitizeAgentDiagnostic(String value) => value
    .replaceAll(
      RegExp(r'\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07]*(?:\x07|\x1B\\))'),
      '',
    )
    .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]'), '')
    .trim();

Future<CodexSession> _openSession(
  RemoteServerClient host,
  String command,
  AgentKind agent,
) async {
  if (host is RemoteServerAgentProcessClient) {
    final session = await (host as RemoteServerAgentProcessClient)
        .openAgentAppServer(agent);
    return _RemoteProcessCodexSession(session);
  }
  if (host is RemoteServerCodexProcessClient) {
    final session = await (host as RemoteServerCodexProcessClient)
        .openCodexAppServer();
    return _RemoteProcessCodexSession(session);
  }
  final session = await host.requireSshClient().execute(command);
  return _SshCodexSession(session);
}

Future<CodexSession> _openDurableSession(
  RemoteServerClient host,
  DurableCodexAppServerCommands commands,
) async {
  final output = await host.run(
    commands.startCommand,
    timeout: const Duration(seconds: 15),
    maxOutputBytes: 32 * 1024,
  );
  final socketLine = output
      .split(RegExp(r'\r?\n'))
      .lastWhere(
        (line) => line.startsWith(_durableSocketMarker),
        orElse: () => '',
      );
  final socketPath = socketLine.isEmpty
      ? ''
      : socketLine.substring(_durableSocketMarker.length).trim();
  if (!socketPath.startsWith('/') || socketPath.length > 4096) {
    throw StateError('远端 Codex app-server 没有返回有效的 Unix socket');
  }

  final channel = await host
      .requireSshClient()
      .forwardLocalUnix(socketPath)
      .timeout(const Duration(seconds: 8));
  return openCodexWebSocketSession(channel);
}

/// Performs an RFC 6455 client handshake over an already-forwarded SSH
/// stream. Exposed at the package boundary so the framing contract can be
/// tested without opening a real SSH connection.
Future<CodexSession> openCodexWebSocketSession(
  SSHSocket channel, {
  String? webSocketKey,
}) async {
  final random = Random.secure();
  final key =
      webSocketKey ??
      base64.encode(
        Uint8List.fromList(List<int>.generate(16, (_) => random.nextInt(256))),
      );
  final session = _WebSocketCodexSession(channel, key);
  channel.sink.add(
    ascii.encode(
      'GET / HTTP/1.1\r\n'
      'Host: localhost\r\n'
      'Upgrade: websocket\r\n'
      'Connection: Upgrade\r\n'
      'Sec-WebSocket-Key: $key\r\n'
      'Sec-WebSocket-Version: 13\r\n'
      '\r\n',
    ),
  );
  await channel.flush();
  try {
    await session.ready.timeout(const Duration(seconds: 8));
    return session;
  } catch (_) {
    session.terminate();
    rethrow;
  }
}

const _durableSocketMarker = '__CODEX_REMOTE_SOCKET=';

class DurableCodexAppServerCommands {
  const DurableCodexAppServerCommands({
    required this.startCommand,
    required this.stopCommand,
    required this.key,
  });

  final String startCommand;
  final String stopCommand;
  final String key;
}

bool supportsDurableCodexAppServer(String remoteCommand) {
  try {
    _durableRemoteCommand(remoteCommand);
    return true;
  } catch (_) {
    return false;
  }
}

DurableCodexAppServerCommands buildDurableCodexAppServerCommands(
  ServerProfile profile,
) {
  final durableRemoteCommand = _durableRemoteCommand(profile.remoteCommand);
  final keyMaterial = <String>[
    profile.id,
    profile.workspace.trim(),
    profile.remoteCommand.trim(),
  ].join('\u0000');
  final key = sha256
      .convert(utf8.encode(keyMaterial))
      .toString()
      .substring(0, 24);
  final workspace = profile.workspace.trim();
  final changeDirectory = workspace.isEmpty
      ? ''
      : 'cd -- ${_shellQuote(workspace)} && ';
  final daemonCommand =
      'if [ -r "\$HOME/.codex/codex-remote.env" ]; then '
      '. "\$HOME/.codex/codex-remote.env"; fi; '
      '$changeDirectory'
      'exec $durableRemoteCommand';
  final paths = _durablePathsScript(key);
  final startScript =
      '''
set -eu
umask 077
$paths
mkdir -p "\$dir"
pid_matches() {
  candidate=\$1
  [ -n "\$candidate" ] && kill -0 "\$candidate" 2>/dev/null || return 1
  if [ -r "/proc/\$candidate/cmdline" ]; then
    tr '\\000' ' ' <"/proc/\$candidate/cmdline" | grep -F -- "\$socket" >/dev/null 2>&1
  fi
}
attempt=0
while ! mkdir "\$lockdir" 2>/dev/null; do
  if [ -f "\$pidfile" ]; then
    pid=\$(cat "\$pidfile" 2>/dev/null || true)
    case "\$pid" in ''|*[!0-9]*) pid='' ;; esac
    if pid_matches "\$pid" && [ -S "\$socket" ]; then
      printf '%s%s\n' '$_durableSocketMarker' "\$socket"
      exit 0
    fi
  fi
  attempt=\$((attempt + 1))
  if [ "\$attempt" -ge 80 ]; then
    echo '等待 Codex app-server 启动锁超时' >&2
    exit 1
  fi
  sleep 0.1
done
trap 'rmdir "\$lockdir" 2>/dev/null || true' EXIT HUP INT TERM
if [ -f "\$pidfile" ]; then
  pid=\$(cat "\$pidfile" 2>/dev/null || true)
  case "\$pid" in ''|*[!0-9]*) pid='' ;; esac
  if pid_matches "\$pid" && [ -S "\$socket" ]; then
    printf '%s%s\n' '$_durableSocketMarker' "\$socket"
    exit 0
  fi
fi
rm -f "\$socket" "\$pidfile"
export CODEX_REMOTE_SOCKET="\$socket"
if command -v setsid >/dev/null 2>&1; then
  nohup setsid sh -c ${_shellQuote(daemonCommand)} </dev/null >"\$logfile" 2>&1 &
else
  nohup sh -c ${_shellQuote(daemonCommand)} </dev/null >"\$logfile" 2>&1 &
fi
pid=\$!
printf '%s\n' "\$pid" >"\$pidfile"
attempt=0
while [ ! -S "\$socket" ]; do
  if ! pid_matches "\$pid"; then
    tail -c 4096 "\$logfile" 2>/dev/null >&2 || true
    exit 1
  fi
  attempt=\$((attempt + 1))
  if [ "\$attempt" -ge 100 ]; then
    echo 'Codex app-server Unix socket 启动超时' >&2
    exit 1
  fi
  sleep 0.1
done
printf '%s%s\n' '$_durableSocketMarker' "\$socket"
''';
  final stopScript =
      '''
set -u
$paths
pid_matches() {
  candidate=\$1
  [ -n "\$candidate" ] && kill -0 "\$candidate" 2>/dev/null || return 1
  if [ -r "/proc/\$candidate/cmdline" ]; then
    tr '\\000' ' ' <"/proc/\$candidate/cmdline" | grep -F -- "\$socket" >/dev/null 2>&1
  fi
}
if [ -f "\$pidfile" ]; then
  pid=\$(cat "\$pidfile" 2>/dev/null || true)
  case "\$pid" in ''|*[!0-9]*) pid='' ;; esac
  if pid_matches "\$pid"; then
    kill "\$pid" 2>/dev/null || true
    attempt=0
    while pid_matches "\$pid" && [ "\$attempt" -lt 20 ]; do
      attempt=\$((attempt + 1))
      sleep 0.1
    done
    if pid_matches "\$pid"; then kill -9 "\$pid" 2>/dev/null || true; fi
  fi
fi
rm -f "\$socket" "\$pidfile"
rmdir "\$lockdir" 2>/dev/null || true
''';
  return DurableCodexAppServerCommands(
    startCommand: 'sh -c ${_shellQuote(startScript)}',
    stopCommand: 'sh -c ${_shellQuote(stopScript)}',
    key: key,
  );
}

/// Returns a bounded, current-SSH-user-only cleanup script for an explicit
/// takeover. Codex has no RPC that releases another app-server's writer;
/// callers must warn that this interrupts every matching Codex app-server.
String buildCodexForceTakeoverScript() => r'''
set -u
terminated=0

is_codex_app_server() {
  candidate="$1"
  [ -r "/proc/$candidate/cmdline" ] || return 1
  command_line="$(tr '\000' ' ' <"/proc/$candidate/cmdline" 2>/dev/null || true)"
  printf '%s' "$command_line" | grep -E 'app-server' >/dev/null 2>&1 || return 1
  printf '%s' "$command_line" | grep -E '(^|/)(codex|codex-cli)(\.js)?( |$)|@openai/codex' >/dev/null 2>&1 || return 1
  printf '%s' "$command_line" | grep -Ei 'opencode|codex-remote-opencode-bridge' >/dev/null 2>&1 && return 1
  return 0
}

terminate_matching() {
  for proc in /proc/[0-9]*; do
    pid="${proc##*/}"
    [ "$pid" = "$$" ] && continue
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    if is_codex_app_server "$pid"; then
      if kill "$1" "$pid" 2>/dev/null; then
        [ "${2:-0}" = 1 ] && terminated=$((terminated + 1))
      fi
    fi
  done
}

terminate_matching -TERM 1
sleep 0.3
terminate_matching -KILL 0
printf 'CODEX_TAKEOVER|terminated|%s\n' "$terminated"
''';

String _durablePathsScript(String key) =>
    '''
base=\${XDG_RUNTIME_DIR:-/tmp/codex-remote-\$(id -u)}
dir="\$base/codex-remote"
socket="\$dir/$key.sock"
pidfile="\$dir/$key.pid"
lockdir="\$dir/$key.lock"
logfile="\$dir/$key.log"
''';

String _durableRemoteCommand(String value) {
  final command = value.trim();
  if (command.isEmpty ||
      !RegExp(r'(^|\s)app-server(?=\s|$)').hasMatch(command)) {
    throw StateError('远程命令不是 Codex app-server');
  }
  if (RegExp(
    r'''--listen(?:\s+|=)(?:"unix://[^\"]*"|'unix://[^']*'|unix://\S*)''',
  ).hasMatch(command)) {
    throw StateError('远程命令已经指定 Unix socket');
  }
  final stdioListen = RegExp(
    r'''--listen(?:\s+|=)(?:"stdio://"|'stdio://'|stdio://)''',
  );
  if (stdioListen.hasMatch(command)) {
    return command.replaceFirst(
      stdioListen,
      r'--listen "unix://$CODEX_REMOTE_SOCKET"',
    );
  }
  final stdioFlag = RegExp(r'(^|\s)--stdio(?=\s|$)');
  if (stdioFlag.hasMatch(command)) {
    return command.replaceFirstMapped(
      stdioFlag,
      (match) => '${match.group(1)}--listen "unix://\$CODEX_REMOTE_SOCKET"',
    );
  }
  if (RegExp(r'(^|\s)--listen(?=\s|=)').hasMatch(command)) {
    throw StateError('远程命令使用了非 stdio listener');
  }
  return '$command --listen "unix://\$CODEX_REMOTE_SOCKET"';
}

bool supportsCodexMetricsRelay(String command) {
  if (!supportsDurableCodexAppServer(command) ||
      RegExp(r'(^|\s)(-c|--config)(=|\s)').hasMatch(command) ||
      RegExp(r'''[;&|<>\n\r`$]''').hasMatch(command)) {
    return false;
  }
  // Runtime discovery shell-quotes absolute paths, including paths with spaces.
  // Inspect the executable token rather than matching the basename followed by
  // whitespace (which silently excluded every discovered quoted executable).
  final match = RegExp(
    r'''^(?:'([^']+)'|"([^"]+)"|([^\s'"]+))\s+app-server\b''',
  ).firstMatch(command.trim());
  if (match == null) return false;
  final executable = match.group(1) ?? match.group(2) ?? match.group(3)!;
  return RegExp(r'(^|/)(codex|codex-remote)$').hasMatch(executable);
}

String buildCodexAppServerCommand(
  ServerProfile profile, {
  String? metricsSource,
}) {
  final remoteCommand = profile.remoteCommand.trim();
  if (remoteCommand.isEmpty) {
    throw StateError('Codex 远程启动命令不能为空');
  }
  final workspace = profile.workspace.trim();
  final changeDirectory = workspace.isEmpty
      ? ''
      : 'cd -- ${_shellQuote(workspace)} && ';
  // Keep the stdio command in the SSH exec foreground. Some SSH servers run
  // the command shell as a process-group leader; wrapping it in `setsid` can
  // fork and let the launcher exit early, which closes stdout before Codex
  // completes its initialize handshake. SSH channel teardown still closes
  // this foreground process, while explicit durable cleanup is handled by the
  // connection manager.
  var launcher = 'exec $remoteCommand';
  if (metricsSource != null && supportsCodexMetricsRelay(remoteCommand)) {
    final script = '$metricsSource\nrunRelay(process.argv[1]);';
    launcher =
        '{ metrics_node=""; '
        'for candidate in "\$(command -v node 2>/dev/null || true)" '
        '"\$HOME"/.local/share/codex-remote/runtime/*/bin/node; do '
        'if [ -x "\$candidate" ] && "\$candidate" -e '
        '${_shellQuote('process.exit(Number(process.versions.node.split(".")[0]) >= 18 ? 0 : 1)')} '
        '>/dev/null 2>&1; then metrics_node="\$candidate"; break; fi; done; '
        'if [ -n "\$metrics_node" ]; then '
        'exec "\$metrics_node" -e ${_shellQuote(script)} -- ${_shellQuote(remoteCommand)}; '
        'else exec $remoteCommand; fi; }';
  }
  return 'if [ -r "\$HOME/.codex/codex-remote.env" ]; then '
      '. "\$HOME/.codex/codex-remote.env"; fi; '
      '$changeDirectory'
      '$launcher';
}

String _shellQuote(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

String? _nonEmpty(String? value) =>
    value?.trim().isNotEmpty == true ? value : null;

bool _isApprovalRequest(String method) => switch (method) {
  'item/commandExecution/requestApproval' ||
  'item/fileChange/requestApproval' ||
  'execCommandApproval' ||
  'applyPatchApproval' ||
  'item/permissions/requestApproval' ||
  'permissions/requestApproval' ||
  'item/tool/requestUserInput' ||
  'tool/requestUserInput' => true,
  _ => false,
};

Map<String, Object?> _approvalResult(
  CodexServerRequest request,
  ApprovalPrompt prompt, {
  required bool accept,
  required Map<String, String> answers,
}) => switch (request.method) {
  'item/commandExecution/requestApproval' ||
  'item/fileChange/requestApproval' => <String, Object?>{
    'decision': accept ? 'accept' : 'decline',
  },
  'execCommandApproval' || 'applyPatchApproval' => <String, Object?>{
    'decision': accept ? 'approved' : 'denied',
  },
  'item/permissions/requestApproval' ||
  'permissions/requestApproval' => <String, Object?>{
    'permissions': accept
        ? request.params['permissions'] ?? const <String, Object?>{}
        : const <String, Object?>{},
    'scope': 'turn',
  },
  'item/tool/requestUserInput' || 'tool/requestUserInput' => <String, Object?>{
    'answers': <String, Object?>{
      if (accept)
        for (final question in prompt.questions)
          if (answers[question.id]?.trim().isNotEmpty == true)
            question.id: <String, Object?>{
              'answers': <String>[answers[question.id]!],
            },
    },
  },
  _ => throw StateError('不支持的审批类型: ${request.method}'),
};
