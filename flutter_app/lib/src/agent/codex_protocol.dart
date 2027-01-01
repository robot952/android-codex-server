import 'dart:convert';

import '../domain/models.dart';
import 'codex_turn_notice.dart';

/// Payload limits mirror the bounds used by the legacy Kotlin adapter.  They
/// apply to values retained by the domain model, rather than changing the
/// wire-level JSON-RPC contract.
const int codexMaxThreadFieldChars = 16 * 1024;
const int codexMaxTimelineTextChars = 256 * 1024;
const int codexMaxCommandOutputChars = 512 * 1024;
const int codexMaxDiffChars = 512 * 1024;
const int codexMaxMetadataPreviewChars = 16 * 1024;
const int codexMaxAggregateDiffChars = codexMaxDiffChars;
const int codexMaxTimelineMetadataChars = codexMaxMetadataPreviewChars;

const int _maxMcpToolImages = 2;
// Combined decoded size per call. The UI only decodes an expanded image.
const int codexMaxMcpToolImageBytes = 4 * 1024 * 1024;

const int _maxPayloadListItems = 1024;
const int _maxObjectEntries = 512;
const int _maxThreadListItems = 1024;
const int _maxModelItems = 512;
const int _maxTimelineTurns = 1024;
const int _maxTimelineItemsPerTurn = 4096;
const int _maxTimelineEntries = 4096;
const int _maxReasoningParts = 64;
const int _maxFileChanges = 256;
const int _maxPayloadDepth = 6;

/// How far a turn must precede a sub-agent's creation before it counts as
/// inherited history. Creation and the first turn can land a millisecond
/// apart, so anything closer is the child's own work.
const int inheritedTurnThresholdMillis = 1000;

const String codexTextTruncationMarker = '\n\n[内容过长，后续已截断]';
const String codexOutputTruncationMarker = '\n\n[命令输出过长，后续已截断]';
const String codexDiffTruncationMarker = '\n\n[差异内容过长，后续已截断]';

// A local presentation marker, not a turn status. Keep the identity in the
// timeline so a cached preview or late stream fragment cannot restore text.
const _restrictedAnswerStatus = 'codex.remote.displayRestricted';
String normalizeCodexAgentMessagePhase(Object? value) {
  if (value == null) return '';
  if (value is! String || value.length > 64) return 'unknown';
  return switch (value.trim()) {
    '' => '',
    'final_answer' || 'finalAnswer' => 'final_answer',
    'partial_answer' || 'partialAnswer' => 'partial_answer',
    'commentary' => 'commentary',
    _ => 'unknown',
  };
}

bool isCodexRestrictedAnswer(TimelineEntry? entry) =>
    entry?.kind == TimelineKind.agentMessage &&
    entry?.status == _restrictedAnswerStatus;

bool isCodexRestrictedAnswerItem(Map<String, Object?> item) {
  if (item['type'] != 'agentMessage') return false;
  final moderation = item['moderation'];
  if (moderation is! Map) return false;
  final display = moderation['display'];
  return display is Map &&
      display['version'] == 1 &&
      (display['mode'] == 'hide' || display['mode'] == 'block');
}

/// Apply recovered display restrictions before a merge chooses between an
/// expanded row, a deferred preview and the live copy of the same item.
/// Returns both input lists untouched in the usual unrestricted case.
(List<TimelineEntry>, List<TimelineEntry>) protectCodexAnswerOverlaps(
  List<TimelineEntry> first,
  List<TimelineEntry> second,
) {
  final restrictions = {
    for (final entries in [first, second])
      for (final row in entries)
        if (isCodexRestrictedAnswer(row)) (row.turnId, row.id): row,
  };
  if (restrictions.isEmpty) return (first, second);
  TimelineEntry protectRow(TimelineEntry row) {
    if (row.kind != TimelineKind.agentMessage) return row;
    final safe = restrictions[(row.turnId, row.id)];
    return safe == null || identical(safe, row)
        ? row
        : safe.copyWith(
            turnStatus: row.turnStatus,
            agentMessagePhase: safe.agentMessagePhase.isEmpty
                ? row.agentMessagePhase
                : safe.agentMessagePhase,
          );
  }

  List<TimelineEntry> protect(List<TimelineEntry> entries) =>
      entries.map(protectRow).toList(growable: false);
  return (protect(first), protect(second));
}

/// Detects the raw object preview emitted by a web-search tool.
///
/// Search results are protocol metadata, not assistant prose. Keeping this
/// check at the protocol boundary prevents an unsupported search payload from
/// being rendered as a huge reasoning paragraph when a provider sends an
/// older or provider-specific item shape.
bool isCodexRawWebSearchPayload(String text) {
  final normalized = text.trim();
  if (normalized.length < 20) return false;
  final lower = normalized.toLowerCase();
  final hasSearchType =
      lower.contains('websearch') || lower.contains('web_search');
  final hasResultShape =
      lower.contains('text_result') ||
      (lower.contains('ref_id') &&
          (lower.contains('snippet') ||
              lower.contains('domain') ||
              lower.contains('url')));
  if (!hasSearchType && !hasResultShape) return false;
  return normalized.startsWith('{') ||
      normalized.startsWith('[') ||
      (hasResultShape &&
          (normalized.contains('{') || normalized.contains('['))) ||
      (hasSearchType && (lower.contains('query') || lower.contains('results')));
}

/// Request identifiers are deliberately type-sensitive: JSON `1` and `"1"`
/// identify different requests.
sealed class CodexRequestId {
  const CodexRequestId();

  const factory CodexRequestId.string(String value) = CodexStringRequestId;
  const factory CodexRequestId.number(num value) = CodexNumericRequestId;

  Object get wireValue;
  bool get isString;

  static CodexRequestId? tryParse(Object? value) => switch (value) {
    String() => CodexRequestId.string(value),
    num() when value.isFinite => CodexRequestId.number(value),
    _ => null,
  };
}

final class CodexStringRequestId extends CodexRequestId {
  const CodexStringRequestId(this.value);

  final String value;

  @override
  String get wireValue => value;

  @override
  bool get isString => true;

  @override
  bool operator ==(Object other) =>
      other is CodexStringRequestId && other.value == value;

  @override
  int get hashCode => Object.hash(CodexStringRequestId, value);

  @override
  String toString() => 'CodexRequestId.string($value)';
}

final class CodexNumericRequestId extends CodexRequestId {
  const CodexNumericRequestId(this.value);

  final num value;

  @override
  num get wireValue => value;

  @override
  bool get isString => false;

  @override
  bool operator ==(Object other) =>
      other is CodexNumericRequestId && other.value == value;

  @override
  int get hashCode => Object.hash(CodexNumericRequestId, value);

  @override
  String toString() => 'CodexRequestId.number($value)';
}

sealed class CodexOutboundMessage {
  const CodexOutboundMessage({required this.generation});

  final int generation;

  Map<String, Object?> toJson();

  /// Encodes one JSON value without a trailing delimiter.
  String encode() => jsonEncode(toJson());

  /// Encodes one complete newline-delimited JSON record.
  String encodeLine() => '${encode()}\n';
}

final class CodexRpcRequest extends CodexOutboundMessage {
  const CodexRpcRequest({
    required super.generation,
    required this.id,
    required this.method,
    this.params = const <String, Object?>{},
  });

  final CodexRequestId id;
  final String method;
  final Map<String, Object?> params;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'method': method,
    'id': id.wireValue,
    'params': params,
  };
}

final class CodexRpcClientNotification extends CodexOutboundMessage {
  const CodexRpcClientNotification({
    required super.generation,
    required this.method,
    this.params = const <String, Object?>{},
  });

  final String method;
  final Map<String, Object?> params;

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'method': method,
    'params': params,
  };
}

/// A structured JSON-RPC error returned by the app-server.
final class CodexRpcError {
  const CodexRpcError({required this.code, required this.message, this.data});

  final int code;
  final String message;
  final Object? data;
}

final class CodexRpcException implements Exception {
  const CodexRpcException({
    required this.id,
    required this.generation,
    required this.error,
  });

  final CodexRequestId id;
  final int generation;
  final CodexRpcError error;

  int get code => error.code;
  String get message => error.message;
  Object? get data => error.data;

  @override
  String toString() =>
      'CodexRpcException($code, $message, id: ${id.wireValue})';
}

/// Writer collisions are distinct from missing, busy, or disconnected threads.
bool isCodexThreadOwnershipError(Object error, {String? threadId}) {
  if (error is CodexThreadOwnedException) {
    return threadId == null || error.threadId == threadId;
  }
  if (error is! CodexRpcException || error.code != -32600) return false;
  final match = RegExp(
    r'^thread (\S+) already has (?:an active|a live local) writer\.?$',
    caseSensitive: false,
  ).firstMatch(error.message.trim());
  return match != null && (threadId == null || match.group(1) == threadId);
}

/// The server confirmed another writer, but its read-only history was unavailable.
final class CodexThreadOwnedException implements Exception {
  const CodexThreadOwnedException({
    required this.threadId,
    required this.ownershipError,
    required this.readError,
  });

  final String threadId;
  final CodexRpcException ownershipError;
  final Object readError;

  @override
  String toString() => '此对话已在另一个应用中打开，暂时无法读取历史。';
}

sealed class CodexInboundMessage {
  const CodexInboundMessage({
    required this.generation,
    required this.raw,
    this.sequence = 0,
  });

  final int generation;
  final Map<String, Object?> raw;
  final int sequence;
}

final class CodexRpcResponse extends CodexInboundMessage {
  const CodexRpcResponse({
    required super.generation,
    required super.raw,
    super.sequence,
    required this.id,
    this.result,
    this.error,
  });

  final CodexRequestId id;
  final Object? result;
  final CodexRpcError? error;

  bool get isError => error != null;

  /// Returns the result or raises a typed exception retaining id, code and data.
  Object? resultOrThrow() {
    final rpcError = error;
    if (rpcError != null) {
      throw CodexRpcException(id: id, generation: generation, error: rpcError);
    }
    return result;
  }
}

final class CodexRpcNotification extends CodexInboundMessage {
  const CodexRpcNotification({
    required super.generation,
    required super.raw,
    super.sequence,
    required this.method,
    required this.params,
    required this.isKnown,
  });

  final String method;
  final Map<String, Object?> params;

  /// Unknown notifications remain available to diagnostics and future reducers.
  final bool isKnown;
}

final class CodexServerRequest extends CodexInboundMessage {
  const CodexServerRequest({
    required super.generation,
    required super.raw,
    super.sequence,
    required this.id,
    required this.method,
    required this.params,
  });

  final CodexRequestId id;
  final String method;
  final Map<String, Object?> params;
}

/// Malformed lines are data, rather than exceptions escaping the read loop.
final class CodexParseError extends CodexInboundMessage {
  const CodexParseError({
    required super.generation,
    super.sequence,
    required this.line,
    required this.message,
    super.raw = const <String, Object?>{},
  });

  final String line;
  final String message;
}

const Set<String> codexKnownNotificationMethods = <String>{
  'turn/started',
  'turn/completed',
  'turn/diff/updated',
  'thread/status/changed',
  'thread/reverted',
  'thread/tokenUsage/updated',
  'thread/name/updated',
  'thread/goal/updated',
  'thread/goal/cleared',
  'item/started',
  'item/completed',
  'item/agentMessage/delta',
  'item/reasoning/summaryPartAdded',
  'item/reasoning/summaryTextDelta',
  'item/reasoning/textDelta',
  'item/commandExecution/outputDelta',
  'item/mcpToolCall/progress',
  'item/fileChange/patchUpdated',
  'item/plan/delta',
};

/// Stateless decoder for one app-server stdout JSONL record.
final class CodexJsonlDecoder {
  const CodexJsonlDecoder({
    this.knownNotificationMethods = codexKnownNotificationMethods,
  });

  final Set<String> knownNotificationMethods;

  CodexInboundMessage decodeLine(
    String line, {
    required int generation,
    int sequence = 0,
  }) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) {
      return CodexParseError(
        generation: generation,
        sequence: sequence,
        line: line,
        message: 'Codex app-server returned an empty line.',
      );
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException catch (error) {
      return CodexParseError(
        generation: generation,
        sequence: sequence,
        line: line,
        message: 'Invalid JSON: ${error.message}',
      );
    }

    final raw = _asObjectMap(decoded);
    if (raw == null) {
      return CodexParseError(
        generation: generation,
        sequence: sequence,
        line: line,
        message: 'A Codex JSONL record must be an object.',
      );
    }

    final hasMethod = raw.containsKey('method');
    final methodValue = raw['method'];
    if (hasMethod) {
      if (methodValue is! String || methodValue.isEmpty) {
        return CodexParseError(
          generation: generation,
          sequence: sequence,
          line: line,
          raw: raw,
          message: 'The JSON-RPC method must be a non-empty string.',
        );
      }
      final params = _paramsObject(raw['params']);
      if (params == null) {
        return CodexParseError(
          generation: generation,
          sequence: sequence,
          line: line,
          raw: raw,
          message: 'Codex app-server params must be an object.',
        );
      }
      if (!raw.containsKey('id')) {
        return CodexRpcNotification(
          generation: generation,
          sequence: sequence,
          raw: raw,
          method: methodValue,
          params: params,
          isKnown: knownNotificationMethods.contains(methodValue),
        );
      }
      final id = _parseRequestId(raw['id']);
      if (id == null) {
        return CodexParseError(
          generation: generation,
          sequence: sequence,
          line: line,
          raw: raw,
          message: 'A JSON-RPC id must be a string or a finite number.',
        );
      }
      return CodexServerRequest(
        generation: generation,
        sequence: sequence,
        raw: raw,
        id: id,
        method: methodValue,
        params: params,
      );
    }

    if (!raw.containsKey('id')) {
      return CodexParseError(
        generation: generation,
        sequence: sequence,
        line: line,
        raw: raw,
        message: 'The JSON-RPC record has neither a method nor an id.',
      );
    }
    final id = _parseRequestId(raw['id']);
    if (id == null) {
      return CodexParseError(
        generation: generation,
        sequence: sequence,
        line: line,
        raw: raw,
        message: 'A JSON-RPC id must be a string or a finite number.',
      );
    }

    final hasResult = raw.containsKey('result');
    final hasError = raw.containsKey('error');
    if (hasResult == hasError) {
      return CodexParseError(
        generation: generation,
        sequence: sequence,
        line: line,
        raw: raw,
        message: 'A response must contain exactly one of result or error.',
      );
    }
    if (hasError) {
      final errorObject = _asObjectMap(raw['error']);
      final code = _strictInt(errorObject?['code']);
      final message = errorObject?['message'];
      if (errorObject == null || code == null || message is! String) {
        return CodexParseError(
          generation: generation,
          sequence: sequence,
          line: line,
          raw: raw,
          message: 'A JSON-RPC error must contain an integer code and message.',
        );
      }
      return CodexRpcResponse(
        generation: generation,
        sequence: sequence,
        raw: raw,
        id: id,
        error: CodexRpcError(
          code: code,
          message: message,
          data: errorObject['data'],
        ),
      );
    }
    return CodexRpcResponse(
      generation: generation,
      sequence: sequence,
      raw: raw,
      id: id,
      result: raw['result'],
    );
  }
}

/// Owns one monotonically increasing connection generation.
///
/// Callers retain the returned [CodexProtocolGeneration] beside async work. A
/// reconnect starts a new generation, after which old lines, results and state
/// commits are ignored instead of overwriting the new connection.
final class CodexProtocolSession {
  CodexProtocolSession({this.decoder = const CodexJsonlDecoder()});

  final CodexJsonlDecoder decoder;
  int _generation = 0;
  int _nextRequestId = 1;
  int _nextInboundSequence = 0;

  int get currentGeneration => _generation;

  CodexProtocolGeneration beginGeneration() {
    _generation += 1;
    _nextRequestId = 1;
    _nextInboundSequence = 0;
    return CodexProtocolGeneration._(this, _generation);
  }

  /// Invalidates every retained scope without opening another connection.
  void invalidateGeneration() {
    _generation += 1;
    _nextRequestId = 1;
    _nextInboundSequence = 0;
  }

  bool isCurrentGeneration(int generation) => generation == _generation;

  CodexRpcRequest _request(
    int generation,
    String method,
    Map<String, Object?> params, {
    CodexRequestId? id,
  }) {
    _requireCurrent(generation);
    final requestId = id ?? CodexRequestId.number(_nextRequestId++);
    return CodexRpcRequest(
      generation: generation,
      id: requestId,
      method: method,
      params: params,
    );
  }

  CodexInboundMessage? _decodeLine(int generation, String line) {
    if (!isCurrentGeneration(generation)) return null;
    final message = decoder.decodeLine(
      line,
      generation: generation,
      sequence: ++_nextInboundSequence,
    );
    return isCurrentGeneration(generation) ? message : null;
  }

  void _requireCurrent(int generation) {
    if (!isCurrentGeneration(generation)) {
      throw StateError('Codex protocol generation $generation is stale.');
    }
  }
}

final class CodexProtocolGeneration {
  const CodexProtocolGeneration._(this._session, this.value);

  final CodexProtocolSession _session;
  final int value;

  bool get isCurrent => _session.isCurrentGeneration(value);

  CodexRpcRequest request(
    String method, {
    Map<String, Object?> params = const <String, Object?>{},
    CodexRequestId? id,
  }) {
    if (method.trim().isEmpty) {
      throw ArgumentError.value(method, 'method', 'must not be empty');
    }
    return _session._request(value, method, params, id: id);
  }

  CodexRpcRequest initialize({
    required String clientVersion,
    String clientName = 'codex_remote_android',
    String clientTitle = 'Codex Remote Android',
    bool experimentalApi = true,
    List<String> optOutNotificationMethods = const <String>[],
  }) => request(
    'initialize',
    params: <String, Object?>{
      'clientInfo': <String, Object?>{
        'name': clientName,
        'title': clientTitle,
        'version': clientVersion,
      },
      'capabilities': <String, Object?>{
        'optOutNotificationMethods': optOutNotificationMethods,
        'experimentalApi': experimentalApi,
      },
    },
  );

  CodexRpcClientNotification initialized() {
    _session._requireCurrent(value);
    return CodexRpcClientNotification(generation: value, method: 'initialized');
  }

  CodexRpcRequest threadList({
    int limit = 100,
    bool archived = false,
    String sortKey = 'updated_at',
    String sortDirection = 'desc',
    String? searchTerm,
    String? cursor,
    List<String>? modelProviders,
    bool useStateDbOnly = false,
  }) {
    if (limit <= 0) {
      throw ArgumentError.value(limit, 'limit', 'must be greater than zero');
    }
    return request(
      'thread/list',
      params: <String, Object?>{
        'limit': limit,
        'archived': archived,
        'sortKey': sortKey,
        'sortDirection': sortDirection,
        if (useStateDbOnly) 'useStateDbOnly': true,
        if (searchTerm?.trim().isNotEmpty ?? false)
          'searchTerm': searchTerm!.trim(),
        if (cursor?.isNotEmpty ?? false) 'cursor': cursor,
        if (modelProviders != null && modelProviders.isNotEmpty)
          'modelProviders': modelProviders
              .map((provider) => provider.trim())
              .where((provider) => provider.isNotEmpty)
              .toList(growable: false),
      },
    );
  }

  CodexRpcRequest threadStart({
    String? cwd,
    String? model,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
    bool ephemeral = false,
    Map<String, Object?>? config,
  }) => request(
    'thread/start',
    params: <String, Object?>{
      if (cwd?.isNotEmpty ?? false) 'cwd': cwd,
      if (model?.isNotEmpty ?? false) 'model': model,
      'approvalPolicy': approvalMode.approvalPolicy,
      'sandbox': (sandbox ?? approvalMode.sandbox).wireValue,
      'ephemeral': ephemeral,
      if (config != null && config.isNotEmpty) 'config': config,
    },
  );

  /// Rebuild only the user and assistant text. Never forward raw source
  /// items, tool calls, encrypted context, or provider response identities.
  CodexRpcRequest threadInjectItems({
    required String threadId,
    required List<({bool assistant, String text})> messages,
  }) {
    _requireNonEmpty(threadId, 'threadId');
    return request(
      'thread/inject_items',
      params: {
        'threadId': threadId,
        'items': [
          for (final message in messages)
            {
              'type': 'message',
              'role': message.assistant ? 'assistant' : 'user',
              if (message.assistant) 'phase': 'final_answer',
              'content': [
                {
                  'type': message.assistant ? 'output_text' : 'input_text',
                  'text': message.text,
                },
              ],
            },
        ],
      },
    );
  }

  CodexRpcRequest threadRead({
    required String threadId,
    bool includeTurns = true,
  }) {
    _requireNonEmpty(threadId, 'threadId');
    return request(
      'thread/read',
      params: <String, Object?>{
        'threadId': threadId,
        'includeTurns': includeTurns,
      },
    );
  }

  CodexRpcRequest threadFork({
    required String threadId,
    required String lastTurnId,
    required ApprovalMode approvalMode,
    SandboxChoice? sandbox,
    Map<String, Object?>? config,
  }) {
    _requireNonEmpty(threadId, 'threadId');
    _requireNonEmpty(lastTurnId, 'lastTurnId');
    return request(
      'thread/fork',
      params: {
        'threadId': threadId,
        'lastTurnId': lastTurnId,
        'excludeTurns': true,
        'approvalPolicy': approvalMode.approvalPolicy,
        'sandbox': (sandbox ?? approvalMode.sandbox).wireValue,
        if (config != null && config.isNotEmpty) 'config': config,
      },
    );
  }

  CodexRpcRequest threadResume({
    required String threadId,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    String itemsView = 'full',
    int limit = 4,
    Map<String, Object?>? config,
  }) {
    _requireNonEmpty(threadId, 'threadId');
    if (limit <= 0) {
      throw ArgumentError.value(limit, 'limit', 'must be greater than zero');
    }
    return request(
      'thread/resume',
      params: <String, Object?>{
        'threadId': threadId,
        'approvalPolicy': approvalMode.approvalPolicy,
        'excludeTurns': true,
        if (config != null && config.isNotEmpty) 'config': config,
        'initialTurnsPage': <String, Object?>{
          'limit': limit,
          'sortDirection': 'desc',
          'itemsView': itemsView,
        },
      },
    );
  }

  CodexRpcRequest threadTurnsList({
    required String threadId,
    required String cursor,
    String itemsView = 'full',
    int limit = 4,
  }) {
    _requireNonEmpty(threadId, 'threadId');
    _requireNonEmpty(cursor, 'cursor');
    if (limit <= 0) {
      throw ArgumentError.value(limit, 'limit', 'must be greater than zero');
    }
    return request(
      'thread/turns/list',
      params: <String, Object?>{
        'threadId': threadId,
        'cursor': cursor,
        'limit': limit,
        'sortDirection': 'desc',
        'itemsView': itemsView,
      },
    );
  }

  CodexRpcRequest threadCompactStart({required String threadId}) {
    _requireNonEmpty(threadId, 'threadId');
    return request(
      'thread/compact/start',
      params: <String, Object?>{'threadId': threadId},
    );
  }

  CodexRpcRequest threadArchive({required String threadId}) {
    _requireNonEmpty(threadId, 'threadId');
    return request(
      'thread/archive',
      params: <String, Object?>{'threadId': threadId},
    );
  }

  CodexRpcRequest threadTurnItems({
    required String threadId,
    required String turnId,
    String? cursor,
    int limit = 4,
  }) {
    _requireNonEmpty(threadId, 'threadId');
    _requireNonEmpty(turnId, 'turnId');
    if (cursor != null) _requireNonEmpty(cursor, 'cursor');
    if (limit <= 0) throw ArgumentError.value(limit, 'limit');
    return request(
      'thread/items/list',
      params: {
        'threadId': threadId,
        'turnId': turnId,
        'sortDirection': 'asc',
        'limit': limit,
        'cursor': ?cursor,
      },
    );
  }

  CodexRpcRequest threadRevert({
    required String threadId,
    required String beforeTurnId,
  }) {
    _requireNonEmpty(threadId, 'threadId');
    _requireNonEmpty(beforeTurnId, 'beforeTurnId');
    return request(
      'thread/revert',
      params: {'threadId': threadId, 'beforeTurnId': beforeTurnId},
    );
  }

  CodexRpcRequest threadRollback({required String threadId, int numTurns = 1}) {
    _requireNonEmpty(threadId, 'threadId');
    if (numTurns <= 0) {
      throw ArgumentError.value(
        numTurns,
        'numTurns',
        'must be greater than zero',
      );
    }
    return request(
      'thread/rollback',
      params: <String, Object?>{'threadId': threadId, 'numTurns': numTurns},
    );
  }

  CodexRpcRequest threadNameSet({
    required String threadId,
    required String name,
  }) {
    _requireNonEmpty(threadId, 'threadId');
    _requireNonEmpty(name, 'name');
    return request(
      'thread/name/set',
      params: <String, Object?>{'threadId': threadId, 'name': name},
    );
  }

  CodexRpcRequest reviewStart({required String threadId}) {
    _requireNonEmpty(threadId, 'threadId');
    return request(
      'review/start',
      params: <String, Object?>{
        'threadId': threadId,
        'target': <String, Object?>{'type': 'uncommittedChanges'},
        'delivery': 'inline',
      },
    );
  }

  CodexRpcRequest threadGoalGet({required String threadId}) {
    _requireNonEmpty(threadId, 'threadId');
    return request(
      'thread/goal/get',
      params: <String, Object?>{'threadId': threadId},
    );
  }

  CodexRpcRequest threadGoalSet({
    required String threadId,
    String? objective,
    ThreadGoalStatus? status,
    int? tokenBudget,
  }) {
    _requireNonEmpty(threadId, 'threadId');
    if (tokenBudget != null && tokenBudget <= 0) {
      throw ArgumentError.value(
        tokenBudget,
        'tokenBudget',
        'must be greater than zero',
      );
    }
    return request(
      'thread/goal/set',
      params: <String, Object?>{
        'threadId': threadId,
        'objective': ?objective,
        'status': ?status?.wireValue,
        'tokenBudget': ?tokenBudget,
      },
    );
  }

  CodexRpcRequest threadGoalClear({required String threadId}) {
    _requireNonEmpty(threadId, 'threadId');
    return request(
      'thread/goal/clear',
      params: <String, Object?>{'threadId': threadId},
    );
  }

  CodexRpcRequest turnStart({
    required String threadId,
    required String text,
    List<PendingAttachment> attachments = const <PendingAttachment>[],
    String? model,
    String? effort,
    String? subagentModel,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
    String? cwd,
  }) => turnStartWithInput(
    threadId: threadId,
    input: buildCodexUserInput(text, attachments),
    model: model,
    effort: effort,
    subagentModel: subagentModel,
    approvalMode: approvalMode,
    sandbox: sandbox,
    cwd: cwd,
  );

  CodexRpcRequest turnStartWithInput({
    required String threadId,
    required List<Map<String, Object?>> input,
    String? model,
    String? effort,
    String? subagentModel,
    ApprovalMode approvalMode = ApprovalMode.requestApproval,
    SandboxChoice? sandbox,
    String? cwd,
  }) {
    _requireNonEmpty(threadId, 'threadId');
    final sandboxChoice = sandbox ?? approvalMode.sandbox;
    return request(
      'turn/start',
      params: <String, Object?>{
        'threadId': threadId,
        'input': input,
        'approvalPolicy': approvalMode.approvalPolicy,
        'sandboxPolicy': <String, Object?>{'type': sandboxChoice.policyType},
        if (model?.isNotEmpty ?? false) 'model': model,
        if (effort?.isNotEmpty ?? false) 'effort': effort,
        if (subagentModel?.isNotEmpty ?? false) 'subagentModel': subagentModel,
        if (cwd?.isNotEmpty ?? false) 'cwd': cwd,
      },
    );
  }

  CodexRpcRequest turnInterrupt({
    required String threadId,
    required String turnId,
  }) {
    _requireNonEmpty(threadId, 'threadId');
    _requireNonEmpty(turnId, 'turnId');
    return request(
      'turn/interrupt',
      params: <String, Object?>{'threadId': threadId, 'turnId': turnId},
    );
  }

  CodexRpcRequest turnSteer({
    required String threadId,
    required String turnId,
    required String text,
    List<PendingAttachment> attachments = const <PendingAttachment>[],
  }) {
    _requireNonEmpty(threadId, 'threadId');
    _requireNonEmpty(turnId, 'turnId');
    return request(
      'turn/steer',
      params: <String, Object?>{
        'threadId': threadId,
        'expectedTurnId': turnId,
        'input': buildCodexUserInput(text, attachments),
      },
    );
  }

  CodexInboundMessage? decodeLine(String line) =>
      _session._decodeLine(value, line);

  /// Applies a synchronous state update only while this scope is current.
  T? commit<T>(T Function() update) => isCurrent ? update() : null;

  /// Awaits work and drops its value if a reconnect happened in the meantime.
  Future<T?> guard<T>(Future<T> operation) async {
    final result = await operation;
    return isCurrent ? result : null;
  }
}

List<Map<String, Object?>> buildCodexUserInput(
  String text,
  List<PendingAttachment> attachments,
) => <Map<String, Object?>>[
  if (text.trim().isNotEmpty) <String, Object?>{'type': 'text', 'text': text},
  for (final attachment in attachments)
    if (attachment.mimeType.startsWith('image/'))
      <String, Object?>{'type': 'localImage', 'path': attachment.remotePath}
    else if (attachment.textContent != null)
      <String, Object?>{
        'type': 'text',
        'text': '文本附件 ${attachment.name}:\n${attachment.textContent}',
      }
    else
      <String, Object?>{
        'type': 'text',
        'text': '附件 ${attachment.name}: ${attachment.remotePath}',
      },
];

/// Domain conversion kept beside the wire codec so controllers do not invent
/// their own compatibility parsing.
abstract final class CodexPayloadParser {
  static List<AgentThread> parseThreads(Object? result) =>
      parseThreadList(result).threads;

  static CodexThreadListPage parseThreadList(Object? result) {
    final root = _asObjectMap(result);
    final threads =
        _payloadList(result, const <String>[
              'data',
              'threads',
              'items',
            ], maxItems: _maxThreadListItems)
            .map(_asObjectMap)
            .whereType<Map<String, Object?>>()
            .map(parseThread)
            .whereType<AgentThread>()
            .toList(growable: false);
    return CodexThreadListPage(
      threads: threads,
      totalCount:
          root?['totalCount'] is int && (root!['totalCount'] as int) >= 0
          ? root['totalCount'] as int
          : null,
      nextCursor: _firstString(
        root ?? const <String, Object?>{},
        const <String>['nextCursor', 'next_cursor'],
      ),
      backwardsCursor: _firstString(
        root ?? const <String, Object?>{},
        const <String>[
          'backwardsCursor',
          'backwards_cursor',
          'previousCursor',
          'previous_cursor',
        ],
      ),
    );
  }

  static AgentThread? parseThread(Map<String, Object?> value) {
    final id = _firstString(value, const <String>[
      'id',
      'threadId',
      'thread_id',
    ], marker: '');
    if (id.isEmpty) return null;
    final preview = _firstString(value, const <String>[
      'preview',
      'summary',
      'lastMessage',
      'last_message',
    ]).trim();
    final cwd = _firstString(value, const <String>[
      'cwd',
      'workingDirectory',
      'working_directory',
    ]);
    final name = _firstString(value, const <String>['name', 'title']).trim();
    final sourceObject = _asObjectMap(value['source']);
    final subAgent = _asObjectMap(
      sourceObject?['subAgent'] ?? sourceObject?['sub_agent'],
    );
    final spawn = _asObjectMap(
      subAgent?['thread_spawn'] ?? subAgent?['threadSpawn'],
    );
    final agentPath = _firstString(spawn ?? const {}, const [
      'agent_path',
      'agentPath',
    ], marker: '').trim();
    final agentName = agentPath.isNotEmpty
        ? agentPath
              .replaceFirst(RegExp(r'[\\/]+$'), '')
              .split(RegExp(r'[\\/]'))
              .last
        : _firstString(spawn ?? const {}, const [
            'agent_nickname',
            'agentNickname',
          ], marker: '');
    final explicitActiveTurn = _firstString(value, const <String>[
      'activeTurnId',
      'active_turn_id',
    ], marker: '');
    final activeTurnId = explicitActiveTurn.isNotEmpty
        ? explicitActiveTurn
        : _activeTurnId(value['turns']);
    final source = threadSource(value);
    final modelProvider = _firstString(value, const <String>[
      'modelProvider',
      'model_provider',
    ]);
    final status = _wireType(value['status']);
    return AgentThread(
      id: id,
      title: source == 'subAgent' && agentName.isNotEmpty
          ? agentName
          : name.isNotEmpty
          ? name
          : _threadFallbackTitle(preview: preview, cwd: cwd),
      preview: preview,
      cwd: cwd,
      source: source,
      modelProvider: modelProvider,
      status: status.isNotEmpty ? status : 'idle',
      createdAt: _firstInt(value, const <String>['createdAt', 'created_at']),
      updatedAt: _firstInt(value, const <String>['updatedAt', 'updated_at']),
      cliVersion: _firstString(value, const <String>[
        'cliVersion',
        'cli_version',
      ]),
      activeTurnId: activeTurnId.isEmpty ? null : activeTurnId,
    );
  }

  /// Normalizes only this thread's identity metadata. No history traversal,
  /// and a forkedFromId is provenance, not an agent parent.
  static String threadSource(Map<String, Object?> thread) {
    if (_isSubAgentThread(thread)) return 'subAgent';
    final source = _sourceLabel(thread['source']);
    return source.isNotEmpty
        ? source
        : _firstString(thread, const [
            'threadSource',
            'thread_source',
          ], marker: '');
  }

  static List<AgentModel> parseModels(Object? result) =>
      _payloadList(result, const <String>[
            'data',
            'models',
            'items',
          ], maxItems: _maxModelItems)
          .map(_asObjectMap)
          .whereType<Map<String, Object?>>()
          .map((value) {
            final id = _firstString(value, const <String>['id', 'model']);
            final model = _firstString(value, const <String>['model', 'id']);
            if (id.isEmpty) return null;
            return AgentModel(
              id: id,
              model: model,
              displayName: _firstString(value, const <String>[
                'displayName',
                'display_name',
                'model',
                'id',
              ]),
              description: _firstString(value, const <String>['description']),
              isDefault: _firstBool(value, const <String>[
                'isDefault',
                'is_default',
              ]),
              defaultEffort: _firstString(value, const <String>[
                'defaultReasoningEffort',
                'defaultEffort',
                'default_reasoning_effort',
              ]),
              efforts: _parseEfforts(
                value['supportedReasoningEfforts'] ??
                    value['supported_reasoning_efforts'] ??
                    value['efforts'],
              ),
              contextWindowTokens: _firstInt(value, const <String>[
                'contextWindowTokens',
                'context_window_tokens',
              ]),
              maxOutputTokens: _firstInt(value, const <String>[
                'maxOutputTokens',
                'max_output_tokens',
              ]),
              isCustom: _firstBool(value, const <String>[
                'isCustom',
                'is_custom',
              ]),
              apiProtocol: switch (_firstString(value, const <String>[
                'apiProtocol',
                'api_protocol',
              ])) {
                'chat_completions' => ModelApiProtocol.chatCompletions,
                'responses' => ModelApiProtocol.responses,
                _ => null,
              },
            );
          })
          .whereType<AgentModel>()
          .toList(growable: false);

  static CodexThreadSnapshot? parseThreadPayload(Object? result) {
    final root = _asObjectMap(result);
    if (root == null) return null;
    final threadObject = _asObjectMap(root['thread']) ?? root;
    final thread = parseThread(threadObject);
    if (thread == null) return null;
    return CodexThreadSnapshot(
      thread: thread,
      timeline: parseTimeline(threadObject),
      tokenUsage: parseTokenUsage(result),
    );
  }

  /// Parses the newest-first page returned by `thread/resume` and restores it
  /// to chronological order before building the domain timeline.
  static CodexThreadSnapshot? parseResumedThread(
    Object? result, {
    bool itemProjection = false,
  }) {
    final root = _asObjectMap(result);
    if (root == null) return null;
    final rawThread = _asObjectMap(root['thread']) ?? root;
    final initialPage = _asObjectMap(root['initialTurnsPage']);
    // `thread.turns` is the legacy, chronological response shape. The paged
    // `initialTurnsPage.data` shape is newest-first because the request uses
    // `sortDirection: desc`; retain the legacy turns when a server includes an
    // empty/malformed page wrapper instead of silently dropping the transcript.
    final pageTurns = initialPage == null
        ? const <Object?>[]
        : _asList(initialPage['data'], maxItems: _maxTimelineTurns);
    final turns = pageTurns.isEmpty
        ? _asList(
            rawThread['turns'],
            maxItems: _maxTimelineTurns,
            fromEnd: true,
          )
        : pageTurns.reversed.toList(growable: false);
    final subAgentCreatedAt = _subAgentCreatedAt(rawThread);
    final subAgentThreadId = _isSubAgentThread(rawThread)
        ? _firstString(rawThread, const ['id', 'threadId', 'thread_id'])
        : null;
    final visibleTurns = _withoutInheritedSubAgentTurns(
      turns,
      subAgentCreatedAt,
      subAgentThreadId: subAgentThreadId,
      ownedTurnIds: subAgentThreadId == null
          ? const <String>{}
          : _asList(
              rawThread['turnIds'],
              maxItems: 10000,
            ).whereType<String>().toSet(),
    );
    final reachedInheritedHistory = visibleTurns.length != turns.length;
    final hydratedThread = Map<String, Object?>.from(rawThread)
      ..['turns'] = visibleTurns;
    final thread = parseThread(hydratedThread);
    if (thread == null) return null;
    final nextTurnsCursor = _firstString(
      initialPage ?? const <String, Object?>{},
      const <String>['nextCursor', 'next_cursor'],
      marker: '',
    ).trim();
    final activeTurn = visibleTurns.reversed
        .map(_asObjectMap)
        .whereType<Map<String, Object?>>()
        .firstWhere(
          (turn) => _wireType(turn['status']) == 'inProgress',
          orElse: () => const <String, Object?>{},
        );
    final activeTurnStartedAtMillis = _normalizeEpochMillis(
      _firstInt(activeTurn, const <String>['startedAt', 'started_at']),
    );
    final parsed = _parseTimeline(
      hydratedThread,
      itemProjection: itemProjection,
    );
    return CodexThreadSnapshot(
      thread: thread,
      timeline: parsed.rows,
      possiblyClipped: _historyPossiblyClipped(
        pageTurns.isEmpty ? rawThread['turns'] : initialPage?['data'],
        visibleTurns,
        parsed.droppedRows,
      ),
      nextTurnsCursor: nextTurnsCursor.isEmpty || reachedInheritedHistory
          ? null
          : nextTurnsCursor,
      tokenUsage: parseTokenUsage(root),
      activeTurnStartedAtMillis: activeTurnStartedAtMillis,
      turnIds: List<String>.unmodifiable(
        visibleTurns
            .map(_asObjectMap)
            .whereType<Map<String, Object?>>()
            .map((turn) => _firstString(turn, const <String>['id'], marker: ''))
            .where((id) => id.isNotEmpty),
      ),
    );
  }

  static CodexTurnsPage parseTurnsPage(
    Object? result, {
    int? subAgentCreatedAt,
    String? subAgentThreadId,
    bool itemProjection = false,
  }) {
    final root = _asObjectMap(result) ?? const <String, Object?>{};
    final rawTurns = _payloadList(root, const <String>[
      'data',
      'turns',
      'items',
    ], maxItems: _maxTimelineTurns);
    final visibleTurns = _withoutInheritedSubAgentTurns(
      rawTurns,
      subAgentCreatedAt,
      subAgentThreadId: subAgentThreadId,
    );
    final reachedInheritedHistory = visibleTurns.length != rawTurns.length;
    final turns = visibleTurns.reversed.toList(growable: false);
    final parsed = _parseTimeline({
      'turns': turns,
    }, itemProjection: itemProjection);
    final nextCursor = _firstString(root, const <String>[
      'nextCursor',
      'next_cursor',
    ], marker: '').trim();
    return CodexTurnsPage(
      timeline: parsed.rows,
      possiblyClipped: _historyPossiblyClipped(
        root['data'] ?? root['turns'] ?? root['items'],
        visibleTurns,
        parsed.droppedRows,
      ),
      nextCursor: nextCursor.isEmpty || reachedInheritedHistory
          ? null
          : nextCursor,
      turnIds: List<String>.unmodifiable(
        turns
            .map(_asObjectMap)
            .whereType<Map<String, Object?>>()
            .map((turn) => _firstString(turn, const <String>['id'], marker: ''))
            .where((id) => id.isNotEmpty),
      ),
    );
  }

  /// Uses explicit parent identities or Codex's UUIDv7 creation order. A
  /// missing timestamp alone is never evidence that valid child work is old.
  static bool isInheritedSubAgentTurn(
    String turnId, {
    required String subAgentThreadId,
    int? subAgentCreatedAt,
    int? turnStartedAt,
    Set<String> inheritedTurnIds = const <String>{},
  }) {
    if (inheritedTurnIds.contains(turnId)) return true;
    final childMillis = _uuidV7EpochMillis(subAgentThreadId);
    final turnMillis = _uuidV7EpochMillis(turnId);
    if (childMillis != null && turnMillis != null) {
      return turnMillis < childMillis;
    }
    final cutoff =
        _normalizeEpochMillis(subAgentCreatedAt ?? 0) ??
        (childMillis == null ? null : childMillis ~/ 1000 * 1000);
    final startedAt = _normalizeEpochMillis(turnStartedAt ?? 0);
    final turnAt = turnMillis ?? startedAt;
    if (cutoff == null || turnAt == null) return false;
    // A child's first turn can start a millisecond before the record that
    // announces the child was written. Only a whole second of separation is
    // evidence that the turn predates this conversation.
    return cutoff - turnAt >= inheritedTurnThresholdMillis;
  }

  static TokenUsage? parseTokenUsage(Object? result) {
    final root = _asObjectMap(result);
    if (root == null) return null;
    final usage =
        _asObjectMap(root['tokenUsage']) ??
        _asObjectMap(_asObjectMap(root['thread'])?['tokenUsage']);
    if (usage == null) return null;

    TokenUsageBreakdown breakdown(Object? value) {
      final object = _asObjectMap(value) ?? const <String, Object?>{};
      return TokenUsageBreakdown(
        cachedInputTokens: _firstInt(object, const <String>[
          'cachedInputTokens',
          'cached_input_tokens',
        ]),
        inputTokens: _firstInt(object, const <String>[
          'inputTokens',
          'input_tokens',
        ]),
        outputTokens: _firstInt(object, const <String>[
          'outputTokens',
          'output_tokens',
        ]),
        reasoningOutputTokens: _firstInt(object, const <String>[
          'reasoningOutputTokens',
          'reasoning_output_tokens',
        ]),
        totalTokens: _firstInt(object, const <String>[
          'totalTokens',
          'total_tokens',
        ]),
      );
    }

    return TokenUsage(
      last: breakdown(usage['last']),
      total: breakdown(usage['total']),
      modelContextWindow: _firstInt(usage, const <String>[
        'modelContextWindow',
        'model_context_window',
      ]),
    );
  }

  static ThreadGoal? parseThreadGoal(
    Object? value, {
    String fallbackThreadId = '',
  }) {
    final goal = _asObjectMap(value);
    if (goal == null) return null;
    final parsedThreadId = _firstString(goal, const <String>[
      'threadId',
      'thread_id',
    ], marker: '');
    return ThreadGoal(
      threadId: parsedThreadId.isEmpty ? fallbackThreadId : parsedThreadId,
      objective: _firstString(goal, const <String>[
        'objective',
        'goal',
      ], maxChars: codexMaxTimelineMetadataChars),
      status: ThreadGoalStatus.fromWire(
        _firstString(goal, const <String>['status'], marker: ''),
      ),
      createdAt: _firstInt(goal, const <String>['createdAt', 'created_at']),
      updatedAt: _firstInt(goal, const <String>['updatedAt', 'updated_at']),
      timeUsedSeconds: _firstInt(goal, const <String>[
        'timeUsedSeconds',
        'time_used_seconds',
      ]),
      tokensUsed: _firstInt(goal, const <String>['tokensUsed', 'tokens_used']),
      tokenBudget: _firstNullableInt(goal, const <String>[
        'tokenBudget',
        'token_budget',
      ]),
    );
  }

  static List<TimelineEntry> parseTimeline(
    Map<String, Object?> thread, {
    bool itemProjection = false,
  }) => _parseTimeline(thread, itemProjection: itemProjection).rows;

  static ({List<TimelineEntry> rows, bool droppedRows}) _parseTimeline(
    Map<String, Object?> thread, {
    required bool itemProjection,
  }) {
    // Walk newest-first so the bounded view always includes the latest turn.
    // Replay collab state updates in chronological order once the retained
    // rows are known: a wait updates earlier spawn rows, never later ones.
    final newestFirst = <TimelineEntry>[];
    final updates = <(Map<String, Object?>, String, int)>[];
    var droppedRows = false;
    final source = _asObjectMap(thread['source']);
    final subAgent = _asObjectMap(source?['subAgent'] ?? source?['sub_agent']);
    final spawn = _asObjectMap(
      subAgent?['thread_spawn'] ?? subAgent?['threadSpawn'],
    );
    final explicitParent = _firstString(thread, const [
      'parentThreadId',
      'parent_thread_id',
    ], marker: '');
    final parentId = explicitParent.isNotEmpty
        ? explicitParent
        : _firstString(spawn ?? const {}, const [
            'parent_thread_id',
            'parentThreadId',
          ], marker: '');
    final rawTurns = thread['turns'];
    if (rawTurns is! List) return (rows: const [], droppedRows: false);
    turns:
    for (final turnValue in rawTurns.reversed.take(_maxTimelineTurns)) {
      final turn = _asObjectMap(turnValue);
      if (turn == null) continue;
      // Older item projections invented "completed" for every historic
      // group. Trust only statuses explicitly sourced from Codex by the relay.
      final rawStatus =
          turn[itemProjection ? 'codexRemoteTurnStatus' : 'status'];
      final turnStatus =
          const {
            'completed',
            'failed',
            'interrupted',
            'inProgress',
          }.contains(rawStatus)
          ? rawStatus as String
          : '';
      final turnId = _firstString(turn, const <String>[
        'id',
        'turnId',
      ], marker: '');
      // A failed turn may have no final assistant item. The error belongs
      // after its items, so add it first while walking newest to oldest.
      if (turnId.isNotEmpty &&
          turnStatus == 'failed' &&
          turn['error'] != null) {
        if (newestFirst.length == _maxTimelineEntries) {
          droppedRows = true;
          break;
        }
        newestFirst.add(
          codexTurnNotice(
            turnId,
            codexTurnErrorText(turn, retry: false),
            retry: false,
          ),
        );
      }
      final rawItems = turn['items'];
      if (rawItems is! List) continue;
      for (final itemValue in rawItems.reversed.take(
        _maxTimelineItemsPerTurn,
      )) {
        final item = _asObjectMap(itemValue);
        if (item == null) continue;
        final entries = parseItems(item, turnId: turnId, historical: true);
        final remaining = _maxTimelineEntries - newestFirst.length;
        droppedRows = entries.length > remaining;
        newestFirst.addAll(
          entries.reversed
              .take(remaining)
              .map(
                (entry) =>
                    parentId.isNotEmpty &&
                        entry.subAgentThreadId == parentId &&
                        const {
                          'interacted',
                          'sendMessage',
                          'sendInput',
                        }.contains(entry.subAgentActivity)
                    ? entry.copyWith(
                        subAgentThreadId: '',
                        subAgentPath: '',
                        subAgentActivity: 'sendMessageToParent',
                      )
                    : entry,
              )
              .map(
                (entry) => turnStatus.isEmpty
                    ? entry
                    : entry.copyWith(turnStatus: turnStatus),
              ),
        );
        if (item['type'] == 'collabAgentToolCall') {
          updates.add((item, turnId, newestFirst.length));
        }
        if (droppedRows) break turns;
      }
    }
    // A parent may finish while its children continue in the background.
    // Only child notifications and collaboration states establish child status.
    if (updates.isEmpty) {
      return (
        rows: List.unmodifiable(newestFirst.reversed),
        droppedRows: droppedRows,
      );
    }
    final result = newestFirst.reversed.toList(growable: false);
    for (final (item, turnId, countFromEnd) in updates.reversed) {
      _applySubAgentStates(
        result,
        item,
        turnId,
        endExclusive: result.length - countFromEnd,
      );
    }
    return (
      rows: List<TimelineEntry>.unmodifiable(result),
      droppedRows: droppedRows,
    );
  }

  /// One collaboration call can target several independently running children.
  /// Keep their thread identities and statuses instead of reducing the call to
  /// an opaque tool row or confusing tool completion with child completion.
  static List<TimelineEntry> parseItems(
    Map<String, Object?> item, {
    required String turnId,
    bool historical = false,
  }) {
    if (_firstString(item, const ['type']) != 'collabAgentToolCall') {
      final entry = parseItem(item, turnId: turnId, historical: historical);
      return entry == null ? const [] : [entry];
    }
    final states =
        _asObjectMap(item['agentsStates'] ?? item['agents_states']) ??
        const <String, Object?>{};
    final tool = _firstString(item, const ['tool'], marker: '');
    final toolStatus = _firstString(item, const ['status'], marker: '');
    final receivers = <String>{
      for (final value in _asList(
        item['receiverThreadIds'] ?? item['receiver_thread_ids'],
      ))
        if (!(tool == 'spawnAgent' && toolStatus == 'failed') &&
            value is String &&
            value.trim().isNotEmpty)
          _bounded(value.trim(), codexMaxThreadFieldChars, ''),
      // Only a spawn receiver is the newly created thread. A states map can
      // mention other collaborators; it is not proof of their lineage.
      if (tool != 'spawnAgent')
        for (final value in states.keys)
          if (value.trim().isNotEmpty)
            _bounded(value.trim(), codexMaxThreadFieldChars, ''),
    };
    final id = _firstString(item, const ['id'], marker: '');
    if (receivers.isEmpty) {
      if (tool != 'spawnAgent') {
        return [_parseToolItem(item: item, id: id, turnId: turnId)];
      }
      return [
        TimelineEntry(
          id: id.isEmpty ? 'collab-${item.hashCode}' : id,
          kind: TimelineKind.subAgent,
          status: toolStatus == 'failed' ? 'errored' : 'pendingInit',
          subAgentActivity: tool,
          turnId: _bounded(turnId, codexMaxThreadFieldChars, ''),
        ),
      ];
    }
    return List.unmodifiable(
      receivers.take(_maxPayloadListItems).map((receiver) {
        final state = _asObjectMap(states[receiver]);
        final rawStatus = _firstString(state ?? const {}, const [
          'status',
        ], marker: '');
        final status = _knownSubAgentStatuses.contains(rawStatus)
            ? rawStatus
            : tool == 'closeAgent' && toolStatus == 'completed'
            ? 'shutdown'
            : tool == 'spawnAgent' && toolStatus != 'failed'
            ? 'pendingInit'
            : 'unknown';
        return TimelineEntry(
          id: 'collab:$id:$receiver',
          kind: TimelineKind.subAgent,
          status: status,
          subAgentThreadId: receiver,
          subAgentActivity: tool,
          text: _firstString(state ?? const {}, const [
            'message',
          ], maxChars: codexMaxTimelineTextChars),
          turnId: _bounded(turnId, codexMaxThreadFieldChars, ''),
        );
      }),
    );
  }

  /// History display tolerates incomplete previews. Replaying a user input
  /// after a destructive edit must never discard part of the original input.
  static TimelineEntry parseEditableUserMessage(
    Map<String, Object?> item, {
    required String turnId,
  }) {
    final id = item['id'];
    final content = item['content'];
    if (item['type'] != 'userMessage' ||
        id is! String ||
        id.trim().isEmpty ||
        id.length > codexMaxThreadFieldChars ||
        content is! List ||
        content.isEmpty ||
        content.length > _maxTimelineItemsPerTurn) {
      throw StateError('无法确认原始用户消息');
    }
    for (final input in content) {
      if (input is Map && input['type'] == 'text' && input['text'] is String) {
        final text = input['text'] as String;
        if (text.length <= codexMaxTimelineTextChars) continue;
      }
      if (input is Map && input['type'] == 'localImage') {
        final path = input['path'];
        if (path is String &&
            path.trim().isNotEmpty &&
            path.length <= codexMaxThreadFieldChars) {
          continue;
        }
      }
      throw StateError('原消息含无法完整重发的内容，请重新发送');
    }
    final entry = _parseUserMessage(item: item, id: id, turnId: turnId);
    if (entry.text.endsWith(codexTextTruncationMarker) ||
        entry.attachments.any((value) => value.remotePath.trim().isEmpty)) {
      throw StateError('原消息内容不完整，请重新发送');
    }
    return entry;
  }

  static TimelineEntry? parseItem(
    Map<String, Object?> item, {
    required String turnId,
    bool historical = false,
  }) {
    final type = _firstString(item, const <String>['type']);
    if (type.isEmpty) return null;
    final parsedId = _firstString(item, const <String>['id'], marker: '');
    final id = parsedId.isNotEmpty ? parsedId : 'item-${item.hashCode}';
    final boundedTurnId = _bounded(turnId, codexMaxThreadFieldChars, '');
    if (isCodexRestrictedAnswerItem(item)) {
      return TimelineEntry(
        id: id,
        turnId: boundedTurnId,
        kind: TimelineKind.agentMessage,
        agentMessagePhase: normalizeCodexAgentMessagePhase(item['phase']),
        status: _restrictedAnswerStatus,
        text: '此回复已按服务端要求隐藏。',
      );
    }
    if (type == 'codexRemoteDeferred') {
      if (item['previewKind'] == 'mcpToolCall') {
        return _parseToolItem(
          item: item,
          id: id,
          turnId: boundedTurnId,
          deferredMcp: true,
        );
      }
      return TimelineEntry(
        id: id,
        kind: switch (item['previewKind']) {
          'agentMessage' => TimelineKind.agentMessage,
          'userMessage' => TimelineKind.userMessage,
          'fileChange' => TimelineKind.fileChange,
          _ => TimelineKind.tool,
        },
        title: _firstString(item, const ['title']),
        agentMessagePhase: item['previewKind'] == 'agentMessage'
            ? normalizeCodexAgentMessagePhase(item['phase'])
            : '',
        text: _firstString(item, const ['text']),
        status: _firstString(item, const ['status']),
        turnId: boundedTurnId,
        detailsItemId: _firstString(item, const [
          'codexRemoteDetailsItemId',
        ], marker: ''),
      );
    }
    return switch (type) {
      'userMessage' => _parseUserMessage(
        item: item,
        id: id,
        turnId: boundedTurnId,
      ),
      'agentMessage' => TimelineEntry(
        id: id,
        kind: TimelineKind.agentMessage,
        text: _sanitizedAgentText(
          _firstString(item, const <String>[
            'text',
          ], maxChars: codexMaxTimelineTextChars),
        ),
        status: _firstString(item, const <String>['phase', 'status']),
        agentMessagePhase: normalizeCodexAgentMessagePhase(item['phase']),
        questions: _parseAsyncQuestions(item, id),
        turnId: boundedTurnId,
      ),
      'reasoning' => _parseReasoningItem(
        item: item,
        id: id,
        turnId: boundedTurnId,
      ),
      'plan' => TimelineEntry(
        id: id,
        kind: TimelineKind.plan,
        title: '计划',
        text: _firstString(item, const <String>[
          'text',
        ], maxChars: codexMaxTimelineTextChars),
        turnId: boundedTurnId,
      ),
      'commandExecution' => TimelineEntry(
        id: id,
        kind: TimelineKind.command,
        title: '终端',
        detailsItemId: _firstString(item, const [
          'codexRemoteDetailsItemId',
        ], marker: ''),
        command: _firstString(item, const <String>[
          'command',
        ], maxChars: codexMaxTimelineTextChars),
        commandAction: _parseCommandAction(item['commandActions']),
        cwd: _firstString(item, const <String>['cwd']),
        output: _firstString(
          item,
          const <String>['aggregatedOutput', 'output'],
          maxChars: codexMaxCommandOutputChars,
          marker: codexOutputTruncationMarker,
        ),
        status: _firstString(item, const <String>['status']),
        turnId: boundedTurnId,
      ),
      'fileChange' => TimelineEntry(
        id: id,
        kind: TimelineKind.fileChange,
        title: '已编辑文件',
        status: _firstString(item, const <String>['status']),
        changes: _parseChanges(item['changes']),
        turnId: boundedTurnId,
      ),
      'subAgentActivity' => TimelineEntry(
        id: id,
        kind: TimelineKind.subAgent,
        text: _firstString(item, const <String>[
          'message',
          'summary',
          'description',
        ], maxChars: codexMaxTimelineTextChars),
        status: _subAgentStatus(_firstString(item, const <String>['kind'])),
        subAgentPath: _firstString(item, const <String>['agentPath']),
        subAgentThreadId: _firstString(item, const <String>[
          'agentThreadId',
        ], marker: ''),
        subAgentActivity: _firstString(item, const <String>['kind']),
        turnId: boundedTurnId,
      ),
      'enteredReviewMode' || 'exitedReviewMode' => TimelineEntry(
        id: id,
        kind: TimelineKind.review,
        title: type == 'enteredReviewMode' ? '开始审核' : '审核完成',
        text: _firstString(item, const <String>[
          'review',
        ], maxChars: codexMaxTimelineTextChars),
        turnId: boundedTurnId,
      ),
      'contextCompaction' => _contextCompactionEntry(
        item: item,
        id: id,
        turnId: boundedTurnId,
        historical: historical,
      ),
      'webSearch' || 'web_search' || 'webSearchCall' || 'web_search_call' =>
        _parseToolItem(item: item, id: id, turnId: boundedTurnId),
      'imageView' || 'imageGeneration' || 'sleep' => TimelineEntry(
        id: id,
        kind: TimelineKind.tool,
        title: switch (type) {
          'imageView' => '查看了图片',
          'imageGeneration' => '生成图片',
          _ => '等待',
        },
        text: _firstString(item, const <String>[
          'path',
          'result',
        ], maxChars: codexMaxTimelineTextChars),
        status: _firstString(item, const <String>['status']),
        turnId: boundedTurnId,
      ),
      'mcpToolCall' ||
      'mcp_tool_call' ||
      'mcpCall' ||
      'mcp_call' ||
      'mcp' ||
      'dynamicToolCall' ||
      'dynamic_tool_call' ||
      'collabAgentToolCall' => _parseToolItem(
        item: item,
        id: id,
        turnId: boundedTurnId,
      ),
      _ =>
        _isWebSearchItem(item)
            ? _parseToolItem(item: item, id: id, turnId: boundedTurnId)
            : TimelineEntry(
                id: id,
                kind: TimelineKind.notice,
                title: type,
                text: _jsonPreview(
                  item,
                  maxChars: codexMaxMetadataPreviewChars,
                ),
                turnId: boundedTurnId,
              ),
    };
  }

  static CommandAction? _parseCommandAction(Object? actions) {
    if (actions is! List) return null;
    for (final raw in actions) {
      final action = _asObjectMap(raw);
      if (action == null) continue;
      final kind = switch (action['type']) {
        'read' => CommandActionKind.read,
        'listFiles' => CommandActionKind.listFiles,
        'search' => CommandActionKind.search,
        _ => null,
      };
      if (kind == null) continue;
      final name = kind == CommandActionKind.read
          ? _commandActionField(action['name'], 160)
          : '';
      return CommandAction(
        kind: kind,
        target: name.isNotEmpty
            ? name
            : _commandActionField(action['path'], 240),
        query: kind == CommandActionKind.search
            ? _commandActionField(action['query'], 160)
            : '',
      );
    }
    return null;
  }

  static String _commandActionField(Object? value, int limit) {
    if (value is! String || value.isEmpty) return '';
    final field = StringBuffer();
    for (final rune in value.runes) {
      final width = rune > 0xffff ? 2 : 1;
      if (field.length + width > limit) break;
      field.writeCharCode(rune >= 0xd800 && rune <= 0xdfff ? 0xfffd : rune);
    }
    return field.toString();
  }

  static List<InputQuestion> _parseAsyncQuestions(
    Map<String, Object?> item,
    String itemId,
  ) {
    if (item['delivery'] != 'async') return const <InputQuestion>[];
    final raw = _asList(item['questions'], maxItems: 16);
    return List<InputQuestion>.unmodifiable(
      raw
          .map(_asObjectMap)
          .whereType<Map<String, Object?>>()
          .toList()
          .asMap()
          .entries
          .map((entry) {
            final value = entry.value;
            final title = _firstString(value, const <String>[
              'title',
              'question',
            ], maxChars: codexMaxTimelineTextChars);
            final options = _asList(value['options'], maxItems: 24)
                .map((option) => option is String ? option : '')
                .where((option) => option.trim().isNotEmpty)
                .map((option) => InputOption(label: _bounded(option, 4096, '')))
                .toList(growable: false);
            return InputQuestion(
              id: 'async:$itemId:${entry.key}',
              header: '需要回答',
              question: title,
              options: options,
              isOther: true,
            );
          })
          .where((question) => question.question.trim().isNotEmpty),
    );
  }

  /// Only an item's own status or a live lifecycle event identifies an active
  /// compaction. The v2 history schema contains just id/type: its enclosing
  /// turn may keep running (or fail later) after the compaction has finished.
  static String contextCompactionStatus(
    Map<String, Object?> item, {
    String lifecycleMethod = '',
  }) {
    final itemStatus = _normalizeContextCompactionStatus(
      _wireType(item['status']),
    );
    if (itemStatus.isNotEmpty) return itemStatus;

    return switch (lifecycleMethod) {
      'item/started' => 'inProgress',
      'item/completed' => 'completed',
      _ => 'completed',
    };
  }

  /// Historical notices are labelled so an old successful compaction cannot
  /// be mistaken for a compaction happening during the current turn.
  static String contextCompactionText(
    String status, {
    bool historical = false,
  }) {
    final normalized = _normalizeContextCompactionStatus(status);
    final text = switch (normalized) {
      'inProgress' => '正在压缩上下文',
      'failed' || 'errored' => '上下文压缩失败',
      'interrupted' || 'cancelled' || 'canceled' || 'aborted' => '上下文压缩已中断',
      'completed' => '上下文已压缩',
      _ => '上下文压缩未完成',
    };
    if (!historical || normalized == 'inProgress') return text;
    return '历史：$text';
  }

  static TimelineEntry _contextCompactionEntry({
    required Map<String, Object?> item,
    required String id,
    required String turnId,
    required bool historical,
  }) {
    final status = contextCompactionStatus(item);
    return TimelineEntry(
      id: id,
      kind: TimelineKind.notice,
      text: contextCompactionText(status, historical: historical),
      status: status,
      turnId: turnId,
    );
  }
}

String _normalizeContextCompactionStatus(String status) {
  final normalized = status.trim();
  return switch (normalized) {
    'in_progress' || 'running' || 'started' || 'pending' => 'inProgress',
    'complete' => 'completed',
    'error' => 'errored',
    _ => normalized,
  };
}

TimelineEntry _parseToolItem({
  required Map<String, Object?> item,
  required String id,
  required String turnId,
  bool deferredMcp = false,
}) {
  final type = item['type'];
  final status = _wireType(item['status']);
  final detailsId = _firstString(item, const [
    'codexRemoteDetailsItemId',
  ], marker: '');
  // Search results have their own display policy. Do not render their raw
  // content, arguments or images even when the caller is an MCP server.
  if (_isWebSearchItem(item)) {
    return TimelineEntry(
      id: id,
      kind: TimelineKind.tool,
      title: '网页搜索',
      text: _webSearchQuery(item),
      status: status.isEmpty ? 'completed' : status,
      turnId: turnId,
      detailsItemId: detailsId,
    );
  }
  var tool = _firstString(
    item,
    const ['tool', 'toolName', 'tool_name', 'name', 'title'],
    maxChars: 256,
    marker: '',
  ).trim();
  var server = _firstString(
    item,
    const [
      'server',
      'serverName',
      'server_name',
      'serverLabel',
      'server_label',
    ],
    maxChars: 160,
    marker: '',
  ).trim();
  final namespace = _firstString(
    item,
    const ['namespace'],
    maxChars: 160,
    marker: '',
  );
  final prefix = _mcpToolName.firstMatch(tool);
  final dynamicTool = type == 'dynamicToolCall' || type == 'dynamic_tool_call';
  final mcp =
      deferredMcp ||
      (type is String && type.startsWith('mcp')) ||
      (dynamicTool &&
          (prefix != null ||
              namespace.startsWith('mcp__') ||
              namespace == 'mcp' ||
              server.isNotEmpty));
  if (!mcp) {
    return TimelineEntry(
      id: id,
      kind: TimelineKind.tool,
      title: tool.isEmpty ? '工具调用' : tool,
      text: _jsonPreview(item['result'], maxChars: codexMaxTimelineTextChars),
      status: status,
      turnId: turnId,
    );
  }
  if (prefix != null) {
    if (server.isEmpty) server = prefix[1]!;
    tool = prefix[2]!;
  } else if (server.isEmpty && namespace.startsWith('mcp__')) {
    server = namespace.substring(5);
  }
  // The Claude bridge includes the server in the human-readable tool name.
  if (server.isNotEmpty && tool.startsWith('$server · ')) {
    tool = tool.substring(server.length + 3);
  }
  final result = deferredMcp
      ? null
      : item['result'] ??
            item['contentItems'] ??
            item['content_items'] ??
            item['output'] ??
            item['content'];
  final rawError = deferredMcp
      ? null
      : item['error'] ?? (result is Map ? result['error'] : null);
  final error = rawError == false || rawError == '' ? null : rawError;
  final failed =
      error != null ||
      item['success'] == false ||
      (result is Map &&
          (result['isError'] == true || result['is_error'] == true));
  final images = <String>[];
  final text = _mcpResult(result, error, images);
  return TimelineEntry(
    id: id,
    turnId: turnId,
    kind: TimelineKind.tool,
    title: tool.isEmpty ? '工具调用' : tool,
    toolServer: server.isEmpty ? 'MCP' : server,
    toolArguments: deferredMcp
        ? ''
        : _mcpArguments(item['arguments'] ?? item['input']),
    toolImageDataUris: List.unmodifiable(images),
    text: text,
    status: failed ? 'failed' : status,
    detailsItemId: detailsId,
  );
}

final _mcpToolName = RegExp(r'^mcp__(.+?)__(.+)$');

String _mcpArguments(Object? arguments) {
  if (arguments is String) {
    // Some bridges send a JSON-encoded object. Apply the same key filtering
    // as native arguments, and do not show malformed, truncated JSON.
    if (arguments.length > codexMaxMetadataPreviewChars) return '[参数过长，已省略]';
    if (arguments.trimLeft().startsWith('{') ||
        arguments.trimLeft().startsWith('[')) {
      try {
        arguments = jsonDecode(arguments);
      } on FormatException {
        return '[参数格式不完整，已省略]';
      }
    }
  }
  if (arguments is Map && arguments.isEmpty) return '';
  return _mcpPreview(arguments, codexMaxMetadataPreviewChars);
}

String _mcpResult(Object? value, Object? error, List<String> images) {
  final result = _asObjectMap(value);
  final content =
      result != null &&
          result.keys.any(
            const {
              'content',
              'structuredContent',
              'structured_content',
              'isError',
              'is_error',
              '_meta',
              'error',
            }.contains,
          )
      ? result['content'] ?? result['text']
      : value;
  final body = StringBuffer();
  var remainingBytes = codexMaxMcpToolImageBytes;
  var omittedImage = false;

  void append(Object? part, {String prefix = ''}) {
    final remaining = codexMaxTimelineTextChars - body.length;
    if (remaining <= 0 || part == null) return;
    final preview = _mcpPreview(part, remaining);
    if (preview.isEmpty) return;
    if (body.isNotEmpty) body.write('\n\n');
    body
      ..write(prefix)
      ..write(preview);
  }

  if (error != null) {
    final message = error is Map ? error['message'] ?? error['error'] : error;
    append(message ?? error, prefix: '错误：');
  }
  final parts = content is List ? content : [content];
  for (final raw in parts.take(_maxPayloadListItems)) {
    final block = _asObjectMap(raw);
    if (block == null) {
      append(raw);
      continue;
    }
    final type = block['type'];
    final resource = _asObjectMap(block['resource']);
    final source = resource ?? block;
    final mime = _firstString(source, const [
      'mimeType',
      'mime_type',
    ], maxChars: 64).toLowerCase();
    if (type == 'image' ||
        type == 'outputImage' ||
        type == 'output_image' ||
        mime.startsWith('image/')) {
      final image = images.length >= _maxMcpToolImages
          ? null
          : _mcpImage(
              source['data'] ??
                  source['blob'] ??
                  source['imageUrl'] ??
                  source['image_url'],
              mime,
              remainingBytes,
            );
      if (image == null) {
        omittedImage = true;
      } else {
        images.add(image.uri);
        remainingBytes -= image.bytes;
      }
    } else if (source['text'] is String) {
      append(source['text']);
    } else {
      append(block);
    }
  }
  final structured =
      result?['structuredContent'] ?? result?['structured_content'];
  if (structured != null) append(structured);
  if (omittedImage) append('[部分图片过大、过多或格式不支持，已省略]');
  if (parts.length > _maxPayloadListItems) append(codexTextTruncationMarker);
  return _bounded(
    body.toString(),
    codexMaxTimelineTextChars,
    codexTextTruncationMarker,
  );
}

final _mcpInvalidBase64 = RegExp(r'[^a-zA-Z0-9+/]');
const _mcpImageTypes = {'image/png', 'image/jpeg', 'image/webp', 'image/gif'};

({String uri, int bytes})? _mcpImage(
  Object? data,
  String mime,
  int remainingBytes,
) {
  if (data is! String ||
      data.isEmpty ||
      data.length > (remainingBytes + 2) ~/ 3 * 4 + 64) {
    return null;
  }
  if (data.startsWith('data:')) {
    final comma = data.indexOf(',');
    if (comma < 0 ||
        comma > 64 ||
        !data.substring(0, comma).endsWith(';base64')) {
      return null;
    }
    mime = data.substring(5, comma - 7).toLowerCase();
    data = data.substring(comma + 1);
  }
  if (!_mcpImageTypes.contains(mime) || data.isEmpty || data.length % 4 != 0) {
    return null;
  }
  final padding = data.endsWith('==')
      ? 2
      : data.endsWith('=')
      ? 1
      : 0;
  final bytes = data.length ~/ 4 * 3 - padding;
  if (bytes > remainingBytes) return null;
  final firstPadding = _mcpInvalidBase64.firstMatch(data)?.start ?? data.length;
  if (firstPadding != data.length - padding) return null;
  return (uri: 'data:$mime;base64,$data', bytes: bytes);
}

final _mcpPrivateKey = RegExp(
  r'(password|passphrase|token|authorization|cookie|secret|api[-_]?key|private[-_]?key)$',
  caseSensitive: false,
);
final _mcpInlineData = RegExp(
  r'''data:[^,;\s]{1,64};base64,[a-z0-9+/=_-]*|"(?:blob|base64|data)"\s*:\s*"[a-z0-9+/=_-]{64,}''',
  caseSensitive: false,
);
final _mcpCredential = RegExp(
  r'''\bBearer\s+[^\s,;"']+|\bsk-[a-z0-9_-]{16,}|(?:password|passphrase|token|secret|api[-_]?key|authorization|cookie)["']?\s*[:=]\s*(?:"[^"]*|'[^']*|(?:Bearer\s+)?[^\s,;"']+)''',
  caseSensitive: false,
);

String mcpProgressPreview(Object? message) =>
    message is String ? _mcpPreview(message, codexMaxMetadataPreviewChars) : '';

String _mcpPreview(Object? value, int limit) {
  final text = _jsonPreview(value, maxChars: limit, mcp: true);
  if (isCodexRawWebSearchPayload(text)) return '[已省略网页搜索元数据]';
  return _bounded(
    text
        .replaceAll(_mcpInlineData, '[已省略二进制内容]')
        .replaceAll(_mcpCredential, '[已隐藏]'),
    limit,
    codexTextTruncationMarker,
  );
}

bool _isWebSearchItem(Map<String, Object?> item) {
  final type = _normalizedSearchName(
    _firstString(item, const <String>['type'], marker: ''),
  );
  if (type == 'websearch' ||
      type == 'web_search' ||
      type == 'websearchcall' ||
      type == 'web_search_call') {
    return true;
  }
  if (type.contains('websearch') || type.contains('web_search')) return true;
  final tool = _normalizedSearchName(
    _firstString(item, const <String>[
      'tool',
      'toolName',
      'tool_name',
      'name',
    ], marker: ''),
  );
  if (tool.contains('websearch') || tool.contains('web_search')) return true;
  for (final key in const <String>['result', 'results', 'output', 'content']) {
    if (_looksLikeWebSearchResult(item[key])) return true;
  }
  return false;
}

String _normalizedSearchName(String value) =>
    value.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '_');

bool _looksLikeWebSearchResult(Object? value, [int depth = 0]) {
  if (depth > 3) return false;
  if (value is List) {
    for (final entry in value.take(16)) {
      if (_looksLikeWebSearchResult(entry, depth + 1)) return true;
    }
    return false;
  }
  final object = _asObjectMap(value);
  if (object == null) return false;
  final keys = object.keys.map((key) => key.toLowerCase()).toSet();
  final type = _normalizedSearchName(
    _firstString(object, const <String>['type'], marker: ''),
  );
  if (type == 'text_result' ||
      type == 'websearch' ||
      type == 'web_search_call') {
    return true;
  }
  if (keys.contains('ref_id') &&
      (keys.contains('snippet') ||
          keys.contains('url') ||
          keys.contains('domain'))) {
    return true;
  }
  for (final key in const <String>[
    'result',
    'results',
    'output',
    'content',
    'data',
  ]) {
    if (object.containsKey(key) &&
        _looksLikeWebSearchResult(object[key], depth + 1)) {
      return true;
    }
  }
  return false;
}

String _webSearchQuery(Map<String, Object?> item) {
  final direct = _firstString(
    item,
    const <String>['query', 'searchQuery', 'search_query'],
    maxChars: codexMaxTimelineTextChars,
    marker: '',
  );
  if (direct.isNotEmpty) return direct;
  final action = _asObjectMap(item['action']);
  final nested = action == null
      ? ''
      : _firstString(
          action,
          const <String>['query', 'q'],
          maxChars: codexMaxTimelineTextChars,
          marker: '',
        );
  if (nested.isNotEmpty) return nested;
  final queries =
      item['queries'] ?? (action == null ? null : action['queries']);
  for (final entry in _asList(queries, maxItems: 4)) {
    if (entry is String && entry.trim().isNotEmpty) {
      return _bounded(
        entry.trim(),
        codexMaxTimelineTextChars,
        codexTextTruncationMarker,
      );
    }
    final object = _asObjectMap(entry);
    final query = object == null
        ? ''
        : _firstString(
            object,
            const <String>['query', 'q'],
            maxChars: codexMaxTimelineTextChars,
            marker: '',
          );
    if (query.isNotEmpty) return query;
  }
  return '已完成网页搜索';
}

final class CodexThreadSnapshot {
  const CodexThreadSnapshot({
    required this.thread,
    required this.timeline,
    this.nextTurnsCursor,
    this.tokenUsage,
    this.activeTurnStartedAtMillis,
    this.turnIds = const <String>[],
    this.possiblyClipped = false,
  });

  final AgentThread thread;
  final List<TimelineEntry> timeline;
  final String? nextTurnsCursor;
  final TokenUsage? tokenUsage;
  final int? activeTurnStartedAtMillis;
  final List<String> turnIds;
  final bool possiblyClipped;
}

final class CodexTurnsPage {
  const CodexTurnsPage({
    required this.timeline,
    this.nextCursor,
    this.turnIds = const <String>[],
    this.possiblyClipped = false,
  });

  final List<TimelineEntry> timeline;
  final String? nextCursor;
  final List<String> turnIds;
  final bool possiblyClipped;
}

// The regular viewer intentionally bounds its parsed timeline. Legacy full
// snapshots can reach these limits without any next cursor. Don't let export
// mistake such a bounded view for the whole conversation.
bool _historyPossiblyClipped(
  Object? rawTurns,
  List<Object?> visibleTurns,
  bool droppedRows,
) {
  if (droppedRows || rawTurns is List && rawTurns.length > _maxTimelineTurns) {
    return true;
  }
  for (final turn in visibleTurns) {
    if (turn is! Map || turn['items'] is! List) continue;
    final items = turn['items'] as List;
    if (items.length > _maxTimelineItemsPerTurn) return true;
    for (final item in items) {
      if (item is Map &&
          item['type'] == 'userMessage' &&
          item['content'] is List &&
          (item['content'] as List).length > _maxTimelineItemsPerTurn) {
        return true;
      }
    }
  }
  return false;
}

final class CodexThreadListPage {
  const CodexThreadListPage({
    required this.threads,
    this.nextCursor,
    this.backwardsCursor,
    this.totalCount,
  });

  final List<AgentThread> threads;
  final String? nextCursor;
  final String? backwardsCursor;
  final int? totalCount;

  bool get hasNextPage => nextCursor?.isNotEmpty ?? false;
}

void _requireNonEmpty(String value, String name) {
  if (value.trim().isEmpty) {
    throw ArgumentError.value(value, name, 'must not be empty');
  }
}

CodexRequestId? _parseRequestId(Object? value) =>
    CodexRequestId.tryParse(value);

Map<String, Object?>? _paramsObject(Object? value) => switch (value) {
  null => const <String, Object?>{},
  _ => _asObjectMap(value),
};

Map<String, Object?>? _asObjectMap(Object? value) {
  if (value is! Map) return null;
  final result = <String, Object?>{};
  for (final entry in value.entries) {
    if (result.length >= _maxObjectEntries) break;
    if (entry.key is! String) return null;
    result[entry.key as String] = entry.value;
  }
  return result;
}

int? _strictInt(Object? value) => value is int ? value : null;

List<Object?> _asList(
  Object? value, {
  int maxItems = _maxPayloadListItems,
  bool fromEnd = false,
}) {
  if (value is! List || maxItems <= 0) return const <Object?>[];
  final length = value.length < maxItems ? value.length : maxItems;
  return List<Object?>.generate(
    length,
    (index) => value[(fromEnd ? value.length - length : 0) + index],
    growable: false,
  );
}

List<Object?> _payloadList(
  Object? value,
  List<String> compatibleKeys, {
  int maxItems = _maxPayloadListItems,
  int depth = 0,
}) {
  if (depth >= _maxPayloadDepth) return const <Object?>[];
  if (value is List) return _asList(value, maxItems: maxItems);
  final object = _asObjectMap(value);
  if (object == null) return const <Object?>[];
  for (final key in compatibleKeys) {
    final candidate = object[key];
    if (candidate is List) return _asList(candidate, maxItems: maxItems);
    if (candidate is Map) {
      final nested = _payloadList(
        candidate,
        compatibleKeys,
        maxItems: maxItems,
        depth: depth + 1,
      );
      if (nested.isNotEmpty) return nested;
    }
  }
  final nestedResult = object['result'];
  return identical(nestedResult, value)
      ? const <Object?>[]
      : _payloadList(
          nestedResult,
          compatibleKeys,
          maxItems: maxItems,
          depth: depth + 1,
        );
}

String _firstString(
  Map<String, Object?> value,
  List<String> keys, {
  int maxChars = codexMaxThreadFieldChars,
  String marker = codexTextTruncationMarker,
}) {
  for (final key in keys) {
    final candidate = value[key];
    if (candidate is String && candidate.isNotEmpty) {
      return _bounded(candidate, maxChars, marker);
    }
  }
  return '';
}

int _firstInt(Map<String, Object?> value, List<String> keys) {
  for (final key in keys) {
    final candidate = value[key];
    if (candidate is int) return candidate;
    if (candidate is num && candidate.isFinite) return candidate.toInt();
    if (candidate is String) {
      final parsed = int.tryParse(candidate);
      if (parsed != null) return parsed;
    }
  }
  return 0;
}

int? _firstNullableInt(Map<String, Object?> value, List<String> keys) {
  for (final key in keys) {
    if (!value.containsKey(key) || value[key] == null) continue;
    final candidate = value[key];
    if (candidate is int) return candidate;
    if (candidate is num && candidate.isFinite) return candidate.toInt();
    if (candidate is String) {
      final parsed = int.tryParse(candidate);
      if (parsed != null) return parsed;
    }
  }
  return null;
}

bool _firstBool(Map<String, Object?> value, List<String> keys) {
  for (final key in keys) {
    final candidate = value[key];
    if (candidate is bool) return candidate;
  }
  return false;
}

String _wireType(Object? value) {
  if (value is String) {
    return _bounded(value, codexMaxThreadFieldChars, codexTextTruncationMarker);
  }
  final object = _asObjectMap(value);
  if (object == null) return '';
  return _firstString(object, const <String>['type', 'status']);
}

String _sourceLabel(Object? value) {
  if (value is String) {
    return _bounded(value, codexMaxThreadFieldChars, codexTextTruncationMarker);
  }
  final object = _asObjectMap(value);
  if (object == null) return '';
  final custom = _firstString(object, const <String>['custom', 'type']);
  if (custom.isNotEmpty) return custom;
  if (object.containsKey('subAgent') || object.containsKey('sub_agent')) {
    return 'subAgent';
  }
  return _jsonPreview(value, maxChars: codexMaxMetadataPreviewChars);
}

bool _isSubAgentThread(Map<String, Object?> thread) {
  if (_firstString(thread, const [
    'parentThreadId',
    'parent_thread_id',
  ]).trim().isNotEmpty) {
    return true;
  }
  final threadSource = _firstString(thread, const <String>[
    'threadSource',
    'thread_source',
  ], marker: '');
  final source = _sourceLabel(thread['source']);
  String normalize(String value) =>
      value.trim().toLowerCase().replaceAll('_', '').replaceAll('-', '');
  return normalize(threadSource) == 'subagent' ||
      normalize(source) == 'subagent';
}

int? _subAgentCreatedAt(Map<String, Object?> thread) {
  if (!_isSubAgentThread(thread)) return null;
  final createdAt = _firstInt(thread, const <String>[
    'createdAt',
    'created_at',
  ]);
  return createdAt > 0 ? createdAt : null;
}

List<Object?> _withoutInheritedSubAgentTurns(
  List<Object?> turns,
  int? subAgentCreatedAt, {
  String? subAgentThreadId,
  Set<String> ownedTurnIds = const <String>{},
}) {
  if (subAgentCreatedAt == null && subAgentThreadId == null) return turns;
  return turns
      .where((value) {
        final turn = _asObjectMap(value);
        if (turn == null) return true;
        final id = _firstString(turn, const ['id'], marker: '');
        // A turn the child record lists as its own is never inherited, so the
        // recorded ids settle the millisecond-adjacent cases outright.
        if (id.isNotEmpty && ownedTurnIds.contains(id)) return true;
        final startedAt = _firstInt(turn, const <String>[
          'startedAt',
          'started_at',
        ]);
        return !CodexPayloadParser.isInheritedSubAgentTurn(
          id,
          subAgentThreadId: subAgentThreadId ?? '',
          subAgentCreatedAt: subAgentCreatedAt,
          turnStartedAt: startedAt,
        );
      })
      .toList(growable: false);
}

final _uuidV7Pattern = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-7[0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$',
);

int? _uuidV7EpochMillis(String value) {
  if (!_uuidV7Pattern.hasMatch(value)) return null;
  return int.tryParse(
    value.substring(0, 8) + value.substring(9, 13),
    radix: 16,
  );
}

String _threadFallbackTitle({required String preview, required String cwd}) {
  final previewLine = preview.split('\n').first.trim();
  if (previewLine.isNotEmpty) {
    return previewLine.length <= 64
        ? previewLine
        : previewLine.substring(0, 64);
  }
  final segments = cwd.split('/').where((part) => part.isNotEmpty).toList();
  return segments.isEmpty ? '未命名任务' : segments.last;
}

String _activeTurnId(Object? turnsValue) {
  if (turnsValue is! List) return '';
  final firstIndex = turnsValue.length > _maxTimelineTurns
      ? turnsValue.length - _maxTimelineTurns
      : 0;
  for (var index = turnsValue.length - 1; index >= firstIndex; index -= 1) {
    final turn = _asObjectMap(turnsValue[index]);
    if (turn == null) continue;
    final status = _wireType(turn['status']);
    if (status == 'inProgress' ||
        status == 'in_progress' ||
        status == 'running') {
      return _firstString(turn, const <String>[
        'id',
        'turnId',
        'turn_id',
      ], marker: '');
    }
  }
  return '';
}

List<String> _parseEfforts(Object? value) =>
    _asList(value, maxItems: _maxReasoningParts)
        .map((entry) {
          if (entry is String) {
            return _bounded(
              entry,
              codexMaxThreadFieldChars,
              codexTextTruncationMarker,
            );
          }
          final object = _asObjectMap(entry);
          return object == null
              ? ''
              : _firstString(object, const <String>[
                  'reasoningEffort',
                  'effort',
                  'reasoning_effort',
                ]);
        })
        .where((entry) => entry.isNotEmpty)
        .toList(growable: false);

TimelineEntry _parseReasoningItem({
  required Map<String, Object?> item,
  required String id,
  required String turnId,
}) {
  final summary = _reasoningParts(item['summary']);
  final content = _reasoningParts(item['content']);
  return TimelineEntry(
    id: id,
    kind: TimelineKind.reasoning,
    title: '思考过程',
    text: _bounded(
      summary.where((part) => part.isNotEmpty).join('\n'),
      codexMaxTimelineTextChars,
      codexTextTruncationMarker,
    ),
    reasoningSummary: summary,
    reasoningContent: content,
    turnId: turnId,
  );
}

TimelineEntry _parseUserMessage({
  required Map<String, Object?> item,
  required String id,
  required String turnId,
}) {
  final textParts = <String>[];
  final attachments = <MessageAttachment>[];
  for (final entry in _asList(
    item['content'],
    maxItems: _maxTimelineItemsPerTurn,
  )) {
    final content = _asObjectMap(entry);
    if (content == null) continue;
    switch (_firstString(content, const <String>['type'])) {
      case 'text':
        final parsed = _parseUserMessageText(
          _firstString(content, const <String>[
            'text',
          ], maxChars: codexMaxTimelineTextChars),
        );
        if (parsed.text.isNotEmpty) textParts.add(parsed.text);
        attachments.addAll(parsed.attachments);
        break;
      case 'localImage':
        final remotePath = _firstString(content, const <String>['path']);
        if (remotePath.isNotEmpty) {
          final name = remotePath.split('/').last.trim();
          attachments.add(
            MessageAttachment(
              name: name.isEmpty ? '图片' : name,
              remotePath: remotePath,
              mimeType: 'image/*',
            ),
          );
        }
        break;
    }
  }
  return TimelineEntry(
    id: id,
    kind: TimelineKind.userMessage,
    text: _bounded(
      textParts.join('\n'),
      codexMaxTimelineTextChars,
      codexTextTruncationMarker,
    ),
    attachments: List<MessageAttachment>.unmodifiable(attachments),
    turnId: turnId,
  );
}

_ParsedUserMessageText _parseUserMessageText(String text) {
  final markers = _transportAttachmentMarker.allMatches(text).toList();
  if (markers.isEmpty) {
    return _ParsedUserMessageText(text: text);
  }

  final visible = StringBuffer();
  final attachments = <MessageAttachment>[];
  var cursor = 0;
  for (var index = 0; index < markers.length; index++) {
    final marker = markers[index];
    if (marker.start > cursor) {
      visible.write(text.substring(cursor, marker.start));
    }

    final inlineText = marker.group(1)?.isNotEmpty == true;
    final name = (marker.group(inlineText ? 2 : 4) ?? '').trim();
    if (inlineText) {
      if (name.isNotEmpty) {
        attachments.add(MessageAttachment(name: name, mimeType: 'text/plain'));
      }
      cursor = index + 1 < markers.length
          ? markers[index + 1].start
          : text.length;
    } else {
      final remotePath = (marker.group(5) ?? '').trim();
      if (name.isNotEmpty && remotePath.isNotEmpty) {
        attachments.add(MessageAttachment(name: name, remotePath: remotePath));
      }
      cursor = marker.end;
    }
  }
  if (cursor < text.length) visible.write(text.substring(cursor));
  return _ParsedUserMessageText(
    text: visible.toString().trim(),
    attachments: List<MessageAttachment>.unmodifiable(attachments),
  );
}

class _ParsedUserMessageText {
  const _ParsedUserMessageText({
    required this.text,
    this.attachments = const <MessageAttachment>[],
  });

  final String text;
  final List<MessageAttachment> attachments;
}

final RegExp _transportAttachmentMarker = RegExp(
  r'[\t ]*(文本附件) ([^\r\n:]+):\r?\n|^[\t ]*(附件) ([^\r\n:]+):[\t ]+([^\r\n]+)',
  multiLine: true,
);

List<String> _reasoningParts(Object? value) {
  var remaining = codexMaxTimelineTextChars;
  final result = <String>[];
  for (final entry in _asList(value, maxItems: _maxReasoningParts)) {
    final object = _asObjectMap(entry);
    final raw = entry is String
        ? entry
        : object == null
        ? ''
        : _firstString(object, const <String>[
            'text',
          ], maxChars: codexMaxTimelineTextChars);
    if (raw.isEmpty || remaining <= 0 || isCodexRawWebSearchPayload(raw)) {
      continue;
    }
    final part = _bounded(raw, remaining, codexTextTruncationMarker);
    result.add(part);
    remaining -= part.length;
    if (part.endsWith(codexTextTruncationMarker)) break;
  }
  return List<String>.unmodifiable(result);
}

String _sanitizedAgentText(String text) =>
    isCodexRawWebSearchPayload(text) ? '' : text;

List<FileChange> _parseChanges(Object? value) {
  var remainingDiffChars = codexMaxDiffChars;
  final result = <FileChange>[];
  for (final entry in _asList(value, maxItems: _maxFileChanges)) {
    final change = _asObjectMap(entry);
    if (change == null) continue;
    final diff = remainingDiffChars <= 0
        ? ''
        : _firstString(
            change,
            const <String>['diff'],
            maxChars: remainingDiffChars,
            marker: codexDiffTruncationMarker,
          );
    remainingDiffChars -= diff.length;
    result.add(
      FileChange(
        path: _firstString(change, const <String>['path']),
        kind: _wireType(change['kind']),
        diff: diff,
      ),
    );
  }
  return List<FileChange>.unmodifiable(result);
}

String _subAgentStatus(String activity) => switch (activity) {
  'started' || 'interacted' => 'running',
  'completed' ||
  'interrupted' ||
  'shutdown' ||
  'notFound' ||
  'pendingInit' => activity,
  'failed' || 'errored' => 'errored',
  _ => 'unknown',
};

const Set<String> _activeSubAgentStatuses = <String>{
  'pendingInit',
  'running',
  'inProgress',
  'started',
  'interacted',
  'unknown',
};

const Set<String> _knownSubAgentStatuses = <String>{
  'pendingInit',
  'running',
  'interrupted',
  'completed',
  'errored',
  'shutdown',
  'notFound',
};

bool _isActiveSubAgentStatus(String status) =>
    _activeSubAgentStatuses.contains(status);

void _applySubAgentStates(
  List<TimelineEntry> entries,
  Map<String, Object?> collabItem,
  String turnId, {
  required int endExclusive,
}) {
  final rawStates = _asObjectMap(
    collabItem['agentsStates'] ?? collabItem['agents_states'],
  );
  if (rawStates == null || rawStates.isEmpty) return;
  final states = <String, String>{};
  for (final entry in rawStates.entries) {
    final value = _asObjectMap(entry.value);
    final status = value == null
        ? ''
        : _firstString(value, const <String>['status'], marker: '');
    if (entry.key.isNotEmpty && _knownSubAgentStatuses.contains(status)) {
      states[entry.key] = status;
    }
  }
  if (states.isEmpty) return;
  for (var index = 0; index < endExclusive; index++) {
    final entry = entries[index];
    if (entry.kind != TimelineKind.subAgent ||
        (turnId.isNotEmpty && entry.turnId != turnId)) {
      continue;
    }
    final status = states[entry.subAgentThreadId];
    if (status == null || status.isEmpty) continue;
    entries[index] = entry.copyWith(
      status: mergeSubAgentStatus(entry.status, status),
    );
  }
}

/// Passive activity can arrive late. Preserve terminal evidence unless a
/// separate, explicit collaboration operation starts another child turn.
String mergeSubAgentStatus(String current, String next) {
  if (_isActiveSubAgentStatus(current)) return next;
  if (!_knownSubAgentStatuses.contains(current) ||
      !_knownSubAgentStatuses.contains(next) ||
      _isActiveSubAgentStatus(next)) {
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

String _jsonPreview(
  Object? value, {
  int maxChars = codexMaxMetadataPreviewChars,
  bool mcp = false,
}) {
  if (value == null || maxChars <= 0) return '';
  final result = StringBuffer();
  var truncated = false;

  void append(String text) {
    if (text.isEmpty) return;
    final remaining = maxChars - result.length;
    if (remaining <= 0) {
      truncated = true;
      return;
    }
    if (text.length <= remaining) {
      result.write(text);
      return;
    }
    result.write(text.substring(0, remaining));
    truncated = true;
  }

  void appendValue(Object? element, int depth) {
    if (result.length >= maxChars) {
      truncated = true;
      return;
    }
    if (depth >= _maxPayloadDepth && (element is List || element is Map)) {
      append(element is List ? '[...]' : '{...}');
      return;
    }
    switch (element) {
      case null:
        append('null');
      case String():
        append(element);
      case num() || bool():
        append(element.toString());
      case List():
        append('[');
        final count = element.length < 32 ? element.length : 32;
        for (var index = 0; index < count; index += 1) {
          if (index > 0) append(', ');
          appendValue(element[index], depth + 1);
        }
        if (element.length > count) append(', ...');
        append(']');
      case Map():
        append('{');
        var index = 0;
        for (final entry in element.entries) {
          if (mcp && entry.key == '_meta') continue;
          if (index >= 32) {
            append(', ...');
            break;
          }
          if (index > 0) append(', ');
          final key = entry.key.toString();
          append(key);
          append(': ');
          if (mcp && _mcpPrivateKey.hasMatch(key)) {
            append('[已隐藏]');
          } else if (mcp &&
              (key == 'blob' ||
                  key == 'base64' ||
                  (key == 'data' &&
                      entry.value is String &&
                      (element['type'] == 'image' ||
                          element['type'] == 'audio' ||
                          element.containsKey('mimeType') ||
                          element.containsKey('mime_type'))))) {
            append('[已省略二进制内容]');
          } else {
            appendValue(entry.value, depth + 1);
          }
          index += 1;
        }
        append('}');
      default:
        append(element.toString());
    }
  }

  appendValue(value, 0);
  final preview = result.toString();
  return truncated
      ? _replaceTailWithMarker(preview, maxChars, codexTextTruncationMarker)
      : preview;
}

String _bounded(String value, int limit, String marker) {
  if (limit <= 0) return '';
  if (value.length <= limit) return value;
  final markerLength = marker.length < limit ? marker.length : limit;
  final contentLength = limit - markerLength;
  return '${value.substring(0, contentLength)}'
      '${marker.substring(0, markerLength)}';
}

String _replaceTailWithMarker(String value, int limit, String marker) {
  if (limit <= 0) return '';
  final markerLength = marker.length < limit ? marker.length : limit;
  final contentLength = limit - markerLength;
  final availableContent = value.length < contentLength
      ? value.length
      : contentLength;
  return '${value.substring(0, availableContent)}'
      '${marker.substring(0, markerLength)}';
}

int? _normalizeEpochMillis(int timestamp) {
  if (timestamp <= 0) return null;
  return timestamp < 100000000000 ? timestamp * 1000 : timestamp;
}

final class CodexJsonRpcEnvelopeHint {
  const CodexJsonRpcEnvelopeHint({this.id, required this.hasMethod});

  final CodexRequestId? id;
  final bool hasMethod;
}

/// Reads only complete top-level fields retained from an oversized JSON line.
/// The full record cannot be decoded because its tail was deliberately
/// discarded, so this bounded scanner recognizes just `id` and `method`.
CodexJsonRpcEnvelopeHint inspectCodexJsonRpcEnvelopePrefix(String value) {
  var index = _skipJsonWhitespace(value, 0);
  if (_characterAt(value, index) != '{') {
    return const CodexJsonRpcEnvelopeHint(hasMethod: false);
  }
  index += 1;
  CodexRequestId? id;
  var hasMethod = false;
  while (index < value.length) {
    index = _skipJsonWhitespace(value, index);
    final current = _characterAt(value, index);
    if (current == '}') break;
    if (current == ',') {
      index += 1;
      continue;
    }
    final key = _parseJsonString(value, index);
    if (key == null) break;
    index = _skipJsonWhitespace(value, key.nextIndex);
    if (_characterAt(value, index) != ':') break;
    index = _skipJsonWhitespace(value, index + 1);
    if (key.value == 'method') hasMethod = true;
    if (key.value == 'id') id = _parseJsonRpcId(value, index);
    final next = _skipJsonValue(value, index);
    if (next == null) break;
    index = next;
  }
  return CodexJsonRpcEnvelopeHint(id: id, hasMethod: hasMethod);
}

({String value, int nextIndex})? _parseJsonString(String value, int start) {
  if (_characterAt(value, start) != '"') return null;
  var escaped = false;
  for (var index = start + 1; index < value.length; index += 1) {
    final character = value[index];
    if (!escaped && character == '"') {
      final token = value.substring(start, index + 1);
      try {
        final decoded = jsonDecode(token);
        return decoded is String
            ? (value: decoded, nextIndex: index + 1)
            : null;
      } on FormatException {
        return null;
      }
    }
    if (character == '\\') {
      escaped = !escaped;
    } else {
      escaped = false;
    }
  }
  return null;
}

CodexRequestId? _parseJsonRpcId(String value, int start) {
  final stringId = _parseJsonString(value, start);
  if (stringId != null) return CodexRequestId.string(stringId.value);
  var end = start;
  while (end < value.length &&
      value[end] != ',' &&
      value[end] != '}' &&
      value[end].trim().isNotEmpty) {
    end += 1;
  }
  final token = value.substring(start, end);
  if (!RegExp(r'^-?(0|[1-9][0-9]*)$').hasMatch(token)) return null;
  final parsed = num.tryParse(token);
  return parsed == null ? null : CodexRequestId.number(parsed);
}

int _skipJsonWhitespace(String value, int start) {
  var index = start;
  while (index < value.length && value[index].trim().isEmpty) {
    index += 1;
  }
  return index;
}

int? _skipJsonValue(String value, int start) {
  final first = _characterAt(value, start);
  if (first == null) return null;
  if (first == '"') return _parseJsonString(value, start)?.nextIndex;
  if (first != '{' && first != '[') {
    var index = start;
    while (index < value.length && value[index] != ',' && value[index] != '}') {
      index += 1;
    }
    return index;
  }
  final closes = <String>[first == '{' ? '}' : ']'];
  var inString = false;
  var escaped = false;
  for (var index = start + 1; index < value.length; index += 1) {
    final character = value[index];
    if (inString) {
      if (!escaped && character == '"') inString = false;
      if (character == '\\') {
        escaped = !escaped;
      } else {
        escaped = false;
      }
      continue;
    }
    switch (character) {
      case '"':
        inString = true;
      case '{':
        closes.add('}');
      case '[':
        closes.add(']');
      case '}' || ']':
        if (closes.isEmpty || closes.removeLast() != character) return null;
        if (closes.isEmpty) return index + 1;
    }
  }
  return null;
}

String? _characterAt(String value, int index) =>
    index >= 0 && index < value.length ? value[index] : null;
