import '../domain/models.dart';
import 'codex_protocol.dart';
import 'codex_turn_notice.dart';
import 'provider_transport_notice.dart';

AppUiState settleActiveTurnLocally(
  AppUiState state, {
  required String threadId,
  required String turnId,
  required bool stopped,
  int? nowMillis,
}) {
  final activeThreadId = state.activeThread?.id ?? '';
  if (threadId.isEmpty || threadId != activeThreadId) return state;
  final currentTurnId = state.activeTurnId?.trim() ?? '';
  final expectedTurnId = turnId.trim();
  if (currentTurnId.isNotEmpty &&
      expectedTurnId.isNotEmpty &&
      currentTurnId != expectedTurnId) {
    return state;
  }
  final resolvedTurnId = expectedTurnId.isNotEmpty
      ? expectedTurnId
      : currentTurnId;
  final now = nowMillis ?? DateTime.now().millisecondsSinceEpoch;
  var next = _updateListedThread(
    state,
    threadId,
    (thread) => thread.copyWith(status: 'idle', activeTurnId: null),
  );
  final activeThread = next.activeThread;
  final timing = next.turnTiming;
  final completedTiming =
      timing != null &&
          timing.threadId == threadId &&
          timing.completedAtMillis == null
      ? timing.copyWith(
          turnId: resolvedTurnId.isEmpty ? timing.turnId : resolvedTurnId,
          completedAtMillis: now,
          stopped: timing.stopped || stopped,
        )
      : timing;
  return next.copyWith(
    activeThread: activeThread?.id == threadId
        ? activeThread!.copyWith(status: 'idle', activeTurnId: null)
        : activeThread,
    activeTurnId: null,
    timeline: clearCodexRetry(next.timeline),
    running: false,
    submitting: false,
    turnTiming: completedTiming,
  );
}

/// Applies one Codex app-server notification to the Flutter domain state.
///
/// Notifications can describe a background thread while another thread is
/// open. Runtime fields are therefore updated in the thread list for every
/// event, while timeline and turn fields are changed only for the active
/// thread. The reducer is pure so protocol behavior can be tested without an
/// SSH channel or a widget tree.
AppUiState reduceCodexNotification(
  AppUiState state,
  CodexRpcNotification notification, {
  int? nowMillis,
}) {
  final method = notification.method;
  final params = notification.params;
  final threadId = _string(params, const ['threadId', 'thread_id']);
  final activeThreadId = state.activeThread?.id;
  final appliesToActive =
      threadId == activeThreadId ||
      (threadId.isEmpty &&
          (state.screen != AppScreen.agentWork ||
              activeThreadId == null ||
              activeThreadId.isEmpty));
  final now = nowMillis ?? DateTime.now().millisecondsSinceEpoch;

  bool isLateSettledEvent([String? eventTurnId]) {
    if (!appliesToActive) return false;
    final turnId = (eventTurnId ?? _turnId(params)).trim();
    if (turnId.isEmpty) return false;
    final timing = state.turnTiming;
    final visibleThreadId = activeThreadId ?? threadId;
    return state.activeTurnId?.trim().isNotEmpty != true &&
        timing?.threadId == visibleThreadId &&
        timing?.turnId?.trim() == turnId &&
        timing?.completedAtMillis != null;
  }

  AppUiState updateRuntime(
    AppUiState current, {
    required String status,
    String? activeTurnId,
  }) {
    if (threadId.isEmpty) return current;
    var next = _updateListedThread(current, threadId, (thread) {
      return thread.copyWith(status: status, activeTurnId: activeTurnId);
    });
    if (appliesToActive && next.activeThread?.id == threadId) {
      next = next.copyWith(
        activeThread: next.activeThread!.copyWith(
          status: status,
          activeTurnId: activeTurnId,
        ),
      );
    }
    return next;
  }

  final deltaEvent =
      method.endsWith('/delta') ||
      method.endsWith('Delta') ||
      method.endsWith('PartAdded');
  final modelOutput = isCodexModelOutput(method, params);
  if (appliesToActive && (deltaEvent || modelOutput)) {
    final turnId = _turnId(params);
    final outputTurn = turnId.isEmpty ? state.activeTurnId : turnId;
    // Use the existing projection check to avoid a second timeline scan
    // for each streamed token.
    var recovered = false;
    for (final entry in state.timeline) {
      if (deltaEvent &&
          entry.detailsItemId.isNotEmpty &&
          entry.detailsItemId == params['itemId'] &&
          entry.turnId == turnId) {
        return state;
      }
      if (modelOutput && isCodexRetry(entry) && entry.turnId == outputTurn) {
        recovered = true;
      }
    }
    if (recovered) {
      state = state.copyWith(
        timeline: clearCodexRetry(state.timeline, turnId: outputTurn),
      );
    }
  }
  switch (method) {
    case 'turn/started':
      final turn = _map(params['turn']);
      final turnId = _string(turn, const ['id', 'turnId', 'turn_id']);
      final resolvedTurnId = turnId.isNotEmpty
          ? turnId
          : _string(params, const ['turnId', 'turn_id']);
      if (appliesToActive &&
          _isSettledTurn(
            state.turnTiming,
            activeThreadId ?? threadId,
            resolvedTurnId,
          )) {
        return state;
      }
      var next = updateRuntime(
        state,
        status: 'active',
        activeTurnId: resolvedTurnId.isEmpty ? null : resolvedTurnId,
      );
      if (!appliesToActive) return next;
      final activeId = activeThreadId ?? threadId;
      final timing = _startTiming(
        next.turnTiming,
        activeId,
        resolvedTurnId,
        now,
      );
      final reported = _string(turn, const [
        'effort',
        'reasoningEffort',
        'reasoning_effort',
      ]);
      next = next.copyWith(
        timeline:
            resolvedTurnId.isNotEmpty && resolvedTurnId != state.activeTurnId
            ? clearCodexRetry(next.timeline)
            : next.timeline,
        activeTurnId: resolvedTurnId.isEmpty
            ? next.activeTurnId
            : resolvedTurnId,
        running: true,
        turnTiming: reported == 'persistent'
            ? timing?.copyWith(effort: reported)
            : timing,
      );
      return next;

    case 'turn/completed':
      final turn = _map(params['turn']);
      final completedId = _string(turn, const ['id', 'turnId', 'turn_id']);
      final turnStatus = _wireStatus(turn?['status']);
      AppUiState recordTurnStatus(AppUiState current) {
        if (threadId.isEmpty ||
            threadId != activeThreadId ||
            completedId.isEmpty) {
          return current;
        }
        // The terminal snapshot can contain the final text/phase or a display
        // restriction even if item/completed was lost during reconnection.
        final items = turn?['items'];
        if (items is List) {
          final originalTimeline = current.timeline;
          var timeline = originalTimeline;
          for (final value in items) {
            if (value is! Map ||
                value['type'] != 'agentMessage' ||
                (value['moderation'] == null && value['phase'] == null)) {
              continue;
            }
            final item = _map(value);
            if (item != null &&
                (isCodexRestrictedAnswerItem(item) || item['phase'] != null)) {
              final row = CodexPayloadParser.parseItem(
                item,
                turnId: completedId,
              );
              if (row != null) timeline = _upsertTimeline(timeline, row);
            }
          }
          if (!identical(timeline, originalTimeline)) {
            current = current.copyWith(timeline: timeline);
          }
        }
        if (!current.timeline.any(
          (row) => row.turnId == completedId && row.turnStatus != turnStatus,
        )) {
          return current;
        }
        // Item completion alone (e.g. a command exiting) isn't proof that the
        // turn succeeded. Only mark rows belonging to this exact thread/turn.
        return current.copyWith(
          timeline: [
            for (final row in current.timeline)
              if (row.turnId == completedId && row.turnStatus != turnStatus)
                row.copyWith(turnStatus: turnStatus)
              else
                row,
          ],
        );
      }
      final currentTurnId = appliesToActive
          ? state.activeTurnId
          : _listedTurnId(state, threadId);
      if (completedId.isNotEmpty &&
          currentTurnId?.isNotEmpty == true &&
          currentTurnId != completedId) {
        // A completion from an older turn can arrive after a new turn starts.
        // Protect background threads too, including a late interrupted turn.
        return recordTurnStatus(state);
      }
      final resolvedTurnId = completedId.isNotEmpty
          ? completedId
          : (state.activeTurnId ?? '');
      var next = updateRuntime(state, status: 'idle', activeTurnId: null);
      if (!appliesToActive) return next;
      final error = turn?['error'] == null
          ? ''
          : codexTurnErrorText(turn!, retry: false);
      next = settleActiveTurnLocally(
        next,
        threadId: activeThreadId ?? threadId,
        turnId: resolvedTurnId,
        stopped: _isStoppedStatus(turnStatus),
        nowMillis: now,
      );
      next = recordTurnStatus(next);
      if (turnStatus == 'failed' &&
          error.isNotEmpty &&
          resolvedTurnId.isNotEmpty) {
        next = next.copyWith(
          timeline: putCodexTurnNotice(
            next.timeline,
            codexTurnNotice(resolvedTurnId, error, retry: false),
          ),
        );
      }
      return error.isEmpty ? next : next.copyWith(error: error);

    case 'thread/status/changed':
      if (threadId.isEmpty) return state;
      final status = _wireStatus(params['status']);
      if (status.isEmpty) return state;
      final listedTurnId = _listedTurnId(state, threadId);
      final announcedTurnId = _string(params, const [
        'activeTurnId',
        'active_turn_id',
        'turnId',
        'turn_id',
      ]);
      final turnId = status == 'active'
          ? (announcedTurnId.isNotEmpty
                ? announcedTurnId
                : (appliesToActive
                      ? (state.activeTurnId ?? listedTurnId)
                      : listedTurnId))
          : null;
      final resolvedTurnId = turnId ?? '';
      final settledActiveWithoutTurnId =
          status == 'active' &&
          appliesToActive &&
          resolvedTurnId.isEmpty &&
          state.activeTurnId == null &&
          state.turnTiming?.threadId == (activeThreadId ?? threadId) &&
          state.turnTiming?.completedAtMillis != null;
      if (status == 'active' &&
          appliesToActive &&
          (settledActiveWithoutTurnId ||
              _isSettledTurn(
                state.turnTiming,
                activeThreadId ?? threadId,
                resolvedTurnId,
              ))) {
        return state;
      }
      final previousActiveTurnId = state.activeTurnId;
      var next = updateRuntime(state, status: status, activeTurnId: turnId);
      if (!appliesToActive) return next;
      final timingThreadId = activeThreadId ?? threadId;
      final timing = status == 'active'
          ? _startTiming(next.turnTiming, timingThreadId, turnId, now)
          : _completeTiming(
              next.turnTiming,
              timingThreadId,
              previousActiveTurnId,
              now,
              stopped: _isStoppedStatus(status),
            );
      return next.copyWith(
        timeline: status != 'active' || turnId != previousActiveTurnId
            ? clearCodexRetry(next.timeline)
            : next.timeline,
        running: status == 'active',
        activeTurnId: turnId,
        turnTiming: timing,
      );

    case 'thread/tokenUsage/updated':
      if (!appliesToActive) return state;
      final usage = CodexPayloadParser.parseTokenUsage(params);
      if (usage == null) return state;
      final previous = state.tokenUsage;
      if (usage.hasKnownContextWindow ||
          previous?.hasKnownContextWindow != true) {
        return state.copyWith(tokenUsage: usage);
      }
      return state;

    case 'thread/name/updated':
      if (!appliesToActive || state.activeThread == null) return state;
      final name = _string(params, const ['threadName', 'name', 'title']);
      if (name.isEmpty) return state;
      final active = state.activeThread!.copyWith(title: name);
      final nextThreads = _replaceThread(
        state.threads,
        active.id,
        (_) => active,
      );
      return state.copyWith(activeThread: active, threads: nextThreads);

    case 'thread/goal/updated':
      if (!appliesToActive) return state;
      final goalMap = _map(params['goal']);
      if (goalMap == null) return state;
      return state.copyWith(activeGoal: _parseGoal(goalMap, threadId));

    case 'thread/goal/cleared':
      return appliesToActive ? state.copyWith(activeGoal: null) : state;

    case 'item/started' || 'item/completed':
      if (!appliesToActive) return state;
      final item = _map(params['item']);
      if (item == null) return state;
      final itemType = _string(item, const ['type']);
      // A parent turn may be settled locally while a background collaborator
      // continues on the same transport. Its lifecycle item is the completion
      // signal the composer uses to update the background-agent panel. Keep
      // that signal after the parent's stop/completion, while still dropping
      // ordinary late command/message items from the settled turn.
      if (isLateSettledEvent() &&
          !_isBackgroundSubAgentLifecycleItem(item) &&
          !isCodexRestrictedAnswerItem(item)) {
        return state;
      }
      if (itemType == 'collabAgentToolCall') {
        final turnId = _turnId(params);
        var timeline = _applySubAgentStates(
          state.timeline
              .where(
                (entry) =>
                    !(entry.detailsItemId == item['id'] &&
                        entry.turnId == turnId),
              )
              .toList(),
          item,
          turnId,
        );
        final entries = CodexPayloadParser.parseItems(item, turnId: turnId);
        // Once creation resolves, replace its unconfirmed placeholder.
        if (entries.any((entry) => entry.subAgentThreadId.isNotEmpty)) {
          final callId = _string(item, const ['id']);
          timeline = timeline
              .where(
                (entry) =>
                    !(entry.kind == TimelineKind.subAgent &&
                        entry.id == callId &&
                        entry.turnId == turnId &&
                        entry.subAgentThreadId.isEmpty),
              )
              .toList(growable: false);
        }
        for (final entry in entries) {
          timeline = _upsertTimeline(timeline, entry);
        }
        return state.copyWith(timeline: timeline);
      }
      var entry = CodexPayloadParser.parseItem(item, turnId: _turnId(params));
      if (entry == null) return state;
      if (entry.toolServer.isNotEmpty && entry.status.isEmpty) {
        entry = entry.copyWith(
          status: method == 'item/started' ? 'inProgress' : 'completed',
        );
      }
      if (entry.kind == TimelineKind.command &&
          method == 'item/completed' &&
          entry.status.trim().isEmpty) {
        entry = entry.copyWith(status: 'completed');
      }
      if (itemType == 'contextCompaction') {
        final status = CodexPayloadParser.contextCompactionStatus(
          item,
          lifecycleMethod: method,
        );
        entry = entry.copyWith(
          text: CodexPayloadParser.contextCompactionText(status),
          status: status,
        );
      }
      var timeline = _upsertTimeline(
        state.timeline,
        entry,
        allowEmptyOptimisticUserMatch: method == 'item/started',
      );
      // An agentMessage with phase=final_answer is content, not a lifecycle
      // event. Codex may still emit commands, tool results, or a later
      // turn/completed after this item; only explicit lifecycle events may
      // clear the running state.
      return state.copyWith(timeline: timeline);

    case 'item/mcpToolCall/progress':
      if (!appliesToActive || isLateSettledEvent()) return state;
      final id = _string(params, const ['itemId', 'item_id']);
      final turn = _turnId(params);
      if (id.isEmpty || turn.isEmpty) return state;
      final index = state.timeline.lastIndexWhere(
        (row) =>
            row.kind == TimelineKind.tool &&
            row.toolServer.isNotEmpty &&
            row.turnId == turn &&
            row.id == id &&
            !_isTerminalCommandStatus(row.status) &&
            !_isTerminalCommandStatus(row.turnStatus),
      );
      if (index == -1) {
        return state;
      }
      final message = mcpProgressPreview(params['message']);
      if (message.isEmpty || message == state.timeline[index].output) {
        return state;
      }
      final timeline = List.of(state.timeline);
      timeline[index] = timeline[index].copyWith(
        output: message,
        status: 'inProgress',
      );
      return state.copyWith(timeline: List.unmodifiable(timeline));

    case 'item/agentMessage/delta':
      if (!appliesToActive) return state;
      if (isLateSettledEvent()) return state;
      final id = _string(params, const ['itemId', 'item_id']);
      if (id.isEmpty) return state;
      final turn = _turnId(params);
      final delta = _string(params, const ['delta']);
      if (isCodexRawWebSearchPayload(delta)) return state;
      return state.copyWith(
        timeline: _updateTimelineEntry(
          state.timeline,
          id: id,
          kind: TimelineKind.agentMessage,
          turnId: turn,
          update: (existing) => isCodexRestrictedAnswer(existing)
              ? existing!
              : (existing ??
                        TimelineEntry(
                          id: id,
                          kind: TimelineKind.agentMessage,
                          turnId: turn,
                        ))
                    .copyWith(
                      text: _appendBounded(
                        existing?.text ?? '',
                        delta,
                        codexMaxTimelineTextChars,
                        codexTextTruncationMarker,
                      ),
                    ),
        ),
      );

    case 'item/reasoning/summaryPartAdded' ||
        'item/reasoning/summaryTextDelta' ||
        'item/reasoning/textDelta':
      if (!appliesToActive) return state;
      if (isLateSettledEvent()) return state;
      return state.copyWith(
        timeline: _reduceReasoningDelta(state.timeline, params),
      );

    case 'item/plan/delta':
      if (!appliesToActive) return state;
      if (isLateSettledEvent()) return state;
      return state.copyWith(
        timeline: _reduceTextDelta(
          state.timeline,
          params,
          kind: TimelineKind.plan,
          title: '计划',
        ),
      );

    case 'item/commandExecution/outputDelta':
      if (!appliesToActive) return state;
      if (isLateSettledEvent()) return state;
      final id = _string(params, const ['itemId', 'item_id']);
      if (id.isEmpty) return state;
      final turn = _turnId(params);
      final existing = _findTimelineEntry(
        state.timeline,
        id: id,
        kind: TimelineKind.command,
        turnId: turn,
      );
      // Projected history has no output prefix. Appending a delta would make
      // a partial body look complete; fetch it on expansion or item/completed.
      if (existing?.detailsItemId.isNotEmpty == true) return state;
      final entry =
          (existing ??
                  TimelineEntry(
                    id: id,
                    kind: TimelineKind.command,
                    title: '终端',
                    status: 'inProgress',
                    turnId: turn,
                  ))
              .copyWith(
                output: _appendBounded(
                  existing?.output ?? '',
                  _string(params, const ['delta']),
                  codexMaxCommandOutputChars,
                  codexOutputTruncationMarker,
                ),
              );
      return state.copyWith(timeline: _upsertTimeline(state.timeline, entry));

    case 'item/fileChange/patchUpdated':
      if (!appliesToActive) return state;
      if (isLateSettledEvent()) return state;
      final id = _string(params, const ['itemId', 'item_id']);
      if (id.isEmpty) return state;
      final changes = params['changes'];
      final item = <String, Object?>{
        'id': id,
        'type': 'fileChange',
        'status': 'inProgress',
        'changes': changes,
      };
      final parsed = CodexPayloadParser.parseItem(
        item,
        turnId: _turnId(params),
      );
      if (parsed == null) return state;
      final previous = _findTimelineEntry(
        state.timeline,
        id: id,
        kind: TimelineKind.fileChange,
        turnId: parsed.turnId,
      );
      final merged = previous == null
          ? parsed
          : parsed.copyWith(
              status: parsed.status.isEmpty ? previous.status : parsed.status,
              changes: parsed.changes.isEmpty
                  ? previous.changes
                  : parsed.changes,
              turnId: parsed.turnId.isEmpty ? previous.turnId : parsed.turnId,
            );
      return state.copyWith(timeline: _upsertTimeline(state.timeline, merged));

    case 'turn/diff/updated':
      if (!appliesToActive) return state;
      if (isLateSettledEvent()) return state;
      return state.copyWith(
        aggregateDiff: _bounded(
          _string(params, const ['diff']),
          codexMaxAggregateDiffChars,
          codexDiffTruncationMarker,
        ),
      );

    case 'error' || 'warning' || 'deprecationNotice' || 'guardianWarning':
      if (!appliesToActive || isLateSettledEvent()) return state;
      final retry = method == 'error' && params['willRetry'] == true;
      final terminalError = method == 'error' && params['willRetry'] == false;
      final message = retry || terminalError
          ? codexTurnErrorText(params, retry: retry)
          : _string(params, const [
              'message',
              'error',
            ]).ifEmpty(() => _string(_map(params['error']), const ['message']));
      if (message.isEmpty) return state;
      final eventTurnId = _turnId(params).trim();
      final currentTurnId = state.activeTurnId?.trim() ?? '';
      if (retry &&
          currentTurnId.isEmpty &&
          !state.running &&
          !state.submitting) {
        return state;
      }
      if ((retry || terminalError) &&
          eventTurnId.isNotEmpty &&
          currentTurnId.isNotEmpty &&
          eventTurnId != currentTurnId) {
        return state;
      }
      if (method == 'warning' && isProviderWebSocketFallback(message)) {
        // This is an internal model-transport fallback. The Agent client
        // already records the raw detail in diagnostics; it is not useful
        // conversation content and must not look like a user-visible error.
        return state;
      }
      final noticeTurn = retry && eventTurnId.isEmpty
          ? currentTurnId
          : eventTurnId;
      final next = state.copyWith(
        timeline: retry || (terminalError && noticeTurn.isNotEmpty)
            ? putCodexTurnNotice(
                state.timeline,
                codexTurnNotice(noticeTurn, message, retry: retry),
              )
            : [
                ...state.timeline,
                TimelineEntry(
                  id: 'notice-${now.toString()}',
                  kind: TimelineKind.notice,
                  text: _bounded(
                    message,
                    codexMaxTimelineTextChars,
                    codexTextTruncationMarker,
                  ),
                ),
              ],
      );
      if (!terminalError ||
          currentTurnId.isEmpty ||
          eventTurnId != currentTurnId) {
        return next;
      }
      // A terminal upstream failure may arrive without turn/completed. Only
      // settle the explicitly identified current turn; transient errors and
      // unscoped notices must not stop a request that is still running.
      return settleActiveTurnLocally(
        next,
        threadId: activeThreadId ?? threadId,
        turnId: eventTurnId,
        stopped: false,
        nowMillis: now,
      ).copyWith(error: message);
    default:
      return state;
  }
}

AppUiState _updateListedThread(
  AppUiState state,
  String threadId,
  AgentThread Function(AgentThread thread) update,
) {
  final index = state.threads.indexWhere((thread) => thread.id == threadId);
  if (index < 0) return state;
  final threads = List<AgentThread>.of(state.threads);
  threads[index] = update(threads[index]);
  return state.copyWith(threads: List<AgentThread>.unmodifiable(threads));
}

List<AgentThread> _replaceThread(
  List<AgentThread> threads,
  String id,
  AgentThread Function(AgentThread thread) update,
) {
  final index = threads.indexWhere((thread) => thread.id == id);
  if (index < 0) return threads;
  final result = List<AgentThread>.of(threads);
  result[index] = update(result[index]);
  return List<AgentThread>.unmodifiable(result);
}

String _turnId(Map<String, Object?> params) {
  final direct = _string(params, const ['turnId', 'turn_id']);
  if (direct.isNotEmpty) return direct;
  final turn = _string(_map(params['turn']), const ['id', 'turnId', 'turn_id']);
  if (turn.isNotEmpty) return turn;
  return _string(_map(params['item']), const ['turnId', 'turn_id']);
}

String _listedTurnId(AppUiState state, String threadId) =>
    state.threads
        .firstWhere(
          (thread) => thread.id == threadId,
          orElse: () => const AgentThread(id: ''),
        )
        .activeTurnId ??
    '';

TimelineEntry? _findTimelineEntry(
  List<TimelineEntry> entries, {
  required String id,
  required TimelineKind kind,
  required String turnId,
}) {
  final index = _timelineEntryIndex(
    entries,
    id: id,
    kind: kind,
    turnId: turnId,
  );
  return index == null ? null : entries[index];
}

bool _hasTimelineIdentity(
  TimelineEntry entry, {
  required String id,
  required TimelineKind kind,
  required String turnId,
}) => entry.id == id && entry.kind == kind && entry.turnId == turnId;

int? _timelineEntryIndex(
  List<TimelineEntry> entries, {
  required String id,
  required TimelineKind kind,
  required String turnId,
}) {
  int? stableCommandIndex;
  for (var index = 0; index < entries.length; index += 1) {
    final entry = entries[index];
    if (_hasTimelineIdentity(entry, id: id, kind: kind, turnId: turnId)) {
      return index;
    }
    if (kind == TimelineKind.command &&
        id.isNotEmpty &&
        entry.kind == TimelineKind.command &&
        entry.id == id) {
      // OpenCode uses a synthetic live turn id and can later return the same
      // command under the user-message turn id. A unique command id is the
      // stable identity in that bridge; only use the fallback while it is
      // unambiguous so genuinely reused ids across turns remain separate.
      if (stableCommandIndex != null) return null;
      stableCommandIndex = index;
    }
  }
  return stableCommandIndex;
}

List<TimelineEntry> _upsertTimeline(
  List<TimelineEntry> current,
  TimelineEntry incoming, {
  bool allowEmptyOptimisticUserMatch = false,
}) {
  final index = _timelineEntryIndex(
    current,
    id: incoming.id,
    kind: incoming.kind,
    turnId: incoming.turnId,
  );
  final result = List<TimelineEntry>.of(current);
  if (index == null) {
    final projectedIndex = result.indexWhere(
      (entry) =>
          entry.detailsItemId == incoming.id && entry.turnId == incoming.turnId,
    );
    if (projectedIndex >= 0) {
      result[projectedIndex] = incoming;
      return List.unmodifiable(result);
    }
    // sendMessage() adds a local user row before the app-server has assigned an
    // item id. The live `item/started`/`item/completed` echo is authoritative;
    // fold it into that row instead of rendering the same prompt twice.
    final optimisticIndex = incoming.kind == TimelineKind.userMessage
        ? findMatchingOptimisticUserTimelineEntry(
            result,
            incoming,
            allowEmptyContent: allowEmptyOptimisticUserMatch,
          )
        : -1;
    final existingUserIndex = optimisticIndex >= 0
        ? optimisticIndex
        : incoming.kind == TimelineKind.userMessage
        ? findMatchingResumedUserTimelineEntry(result, incoming)
        : -1;
    if (existingUserIndex >= 0) {
      result[existingUserIndex] = mergeCodexTimelineEntry(
        result[existingUserIndex],
        incoming,
      );
    } else {
      result.add(incoming);
    }
  } else {
    result[index] = mergeCodexTimelineEntry(result[index], incoming);
  }
  return List<TimelineEntry>.unmodifiable(result);
}

/// Reconnects can replay a formal user item with a fresh id. Once the
/// optimistic row has already been replaced, keep that replay from creating
/// another identical bubble in the same turn.
int findMatchingResumedUserTimelineEntry(
  List<TimelineEntry> entries,
  TimelineEntry incoming,
) {
  if (incoming.kind != TimelineKind.userMessage ||
      incoming.turnId.trim().isEmpty ||
      (incoming.text.trim().isEmpty && incoming.attachments.isEmpty)) {
    return -1;
  }
  final incomingText = incoming.text.trim();
  for (var index = entries.length - 1; index >= 0; index -= 1) {
    final candidate = entries[index];
    if (candidate.kind != TimelineKind.userMessage ||
        candidate.turnId != incoming.turnId ||
        candidate.text.trim() != incomingText) {
      continue;
    }
    if (incoming.attachments.isNotEmpty &&
        !_sameAttachmentSet(candidate.attachments, incoming.attachments)) {
      continue;
    }
    return index;
  }
  return -1;
}

int findMatchingOptimisticUserTimelineEntry(
  List<TimelineEntry> entries,
  TimelineEntry incoming, {
  required bool allowEmptyContent,
}) {
  final incomingText = incoming.text.trim();
  for (var index = entries.length - 1; index >= 0; index -= 1) {
    final candidate = entries[index];
    if (!candidate.id.startsWith('local-user-') ||
        candidate.kind != TimelineKind.userMessage) {
      continue;
    }
    if (incomingText.isEmpty) {
      if (incoming.attachments.isNotEmpty) {
        if (candidate.text.trim().isNotEmpty) continue;
        if (!_sameAttachmentSet(candidate.attachments, incoming.attachments)) {
          continue;
        }
      } else if (!allowEmptyContent) {
        continue;
      }
      if (candidate.turnId.isNotEmpty &&
          incoming.turnId.isNotEmpty &&
          candidate.turnId != incoming.turnId) {
        continue;
      }
      return index;
    }
    if (candidate.text.trim() != incomingText) continue;
    if (incoming.attachments.isNotEmpty &&
        !_sameAttachmentSet(candidate.attachments, incoming.attachments)) {
      continue;
    }
    return index;
  }
  return -1;
}

bool _sameAttachmentSet(
  List<MessageAttachment> first,
  List<MessageAttachment> second,
) {
  if (first.length != second.length) return false;
  for (final attachment in second) {
    final found = first.any((candidate) {
      final candidatePath = candidate.remotePath.trim();
      final attachmentPath = attachment.remotePath.trim();
      final candidateIsImage = candidate.mimeType.startsWith('image/');
      final attachmentIsImage = attachment.mimeType.startsWith('image/');
      final samePath =
          candidatePath.isNotEmpty &&
          attachmentPath.isNotEmpty &&
          candidatePath == attachmentPath;
      final sameIdentity = candidatePath.isNotEmpty && attachmentPath.isNotEmpty
          ? samePath
          : candidateIsImage || attachmentIsImage
          ? false
          : candidate.name.trim() == attachment.name.trim();
      final sameMime =
          candidate.mimeType == attachment.mimeType ||
          candidateIsImage && attachmentIsImage ||
          candidate.mimeType == 'image/*' ||
          attachment.mimeType == 'image/*';
      // A remote path is the upload identity. The server can normalize or
      // omit MIME metadata while replaying the same path, so don't let that
      // transport detail create a second user row.
      return sameIdentity && (samePath || sameMime);
    });
    if (!found) return false;
  }
  return true;
}

List<TimelineEntry> _updateTimelineEntry(
  List<TimelineEntry> current, {
  required String id,
  required TimelineKind kind,
  required String turnId,
  required TimelineEntry Function(TimelineEntry? existing) update,
}) {
  final result = List<TimelineEntry>.of(current);
  final index = _timelineEntryIndex(result, id: id, kind: kind, turnId: turnId);
  final next = update(index == null ? null : result[index]);
  if (index == null) {
    result.add(next);
  } else {
    result[index] = next;
  }
  return List<TimelineEntry>.unmodifiable(result);
}

TimelineEntry mergeCodexTimelineEntry(
  TimelineEntry previous,
  TimelineEntry incoming,
) {
  final sameTurn =
      previous.turnId.isEmpty ||
      incoming.turnId.isEmpty ||
      previous.turnId == incoming.turnId;
  final phase =
      incoming.agentMessagePhase.isEmpty &&
          sameTurn &&
          previous.id == incoming.id &&
          previous.kind == TimelineKind.agentMessage &&
          incoming.kind == TimelineKind.agentMessage
      ? previous.agentMessagePhase
      : incoming.agentMessagePhase;
  if (sameTurn &&
      previous.id == incoming.id &&
      previous.kind == TimelineKind.agentMessage &&
      incoming.kind == TimelineKind.agentMessage &&
      (isCodexRestrictedAnswer(incoming) ||
          isCodexRestrictedAnswer(previous))) {
    // A display restriction replaces the entire row (including questions
    // and detail links); neither optimistic previews nor replay can undo it.
    final restricted = isCodexRestrictedAnswer(incoming) ? incoming : previous;
    return restricted.copyWith(
      agentMessagePhase: restricted.agentMessagePhase.isNotEmpty
          ? restricted.agentMessagePhase
          : phase,
      turnStatus: incoming.turnStatus.isNotEmpty
          ? incoming.turnStatus
          : previous.turnStatus,
    );
  }
  final sameCommand =
      previous.kind == TimelineKind.command &&
      incoming.kind == TimelineKind.command &&
      previous.id == incoming.id;
  final sameMcp =
      sameTurn &&
      previous.id == incoming.id &&
      previous.toolServer.isNotEmpty &&
      incoming.toolServer.isNotEmpty;
  if (sameMcp &&
      _isTerminalCommandStatus(previous.status) &&
      _isActiveCommandStatus(incoming.status)) {
    return previous;
  }
  final mergedStatus =
      previous.kind == TimelineKind.subAgent &&
          _isTerminalSubAgentStatus(previous.status) &&
          _isActiveSubAgentStatus(incoming.status) &&
          sameTurn
      ? previous.status
      : previous.kind == TimelineKind.subAgent &&
            _isTerminalSubAgentStatus(previous.status) &&
            _isTerminalSubAgentStatus(incoming.status) &&
            sameTurn
      ? _strongerTerminalSubAgentStatus(previous.status, incoming.status)
      : sameCommand &&
            _isTerminalCommandStatus(previous.status) &&
            _isActiveCommandStatus(incoming.status)
      ? previous.status
      : incoming.status.isEmpty
      ? previous.status
      : incoming.status;
  return incoming.copyWith(
    agentMessagePhase: phase,
    title: incoming.title.isEmpty || (sameMcp && incoming.title == '工具调用')
        ? previous.title
        : incoming.title,
    toolServer: sameMcp && incoming.toolServer == 'MCP'
        ? previous.toolServer
        : incoming.toolServer,
    toolArguments: sameMcp && incoming.toolArguments.isEmpty
        ? previous.toolArguments
        : incoming.toolArguments,
    toolImageDataUris: sameMcp && incoming.toolImageDataUris.isEmpty
        ? previous.toolImageDataUris
        : incoming.toolImageDataUris,
    text: incoming.text.isEmpty ? previous.text : incoming.text,
    status: mergedStatus,
    command: incoming.command.isEmpty ? previous.command : incoming.command,
    commandAction:
        incoming.commandAction ??
        (sameCommand && previous.turnId == incoming.turnId
            ? previous.commandAction
            : null),
    cwd: incoming.cwd.isEmpty ? previous.cwd : incoming.cwd,
    output: sameMcp && _isTerminalCommandStatus(mergedStatus)
        ? ''
        : incoming.output.isEmpty
        ? previous.output
        : incoming.output,
    changes: incoming.changes.isEmpty ? previous.changes : incoming.changes,
    attachments: incoming.attachments.isEmpty
        ? previous.attachments
        : incoming.attachments,
    turnId: incoming.turnId.isEmpty ? previous.turnId : incoming.turnId,
    turnStatus: incoming.turnStatus.isEmpty && sameTurn
        ? previous.turnStatus
        : incoming.turnStatus,
    subAgentPath: incoming.subAgentPath.isEmpty
        ? previous.subAgentPath
        : incoming.subAgentPath,
    subAgentThreadId: incoming.subAgentThreadId.isEmpty
        ? previous.subAgentThreadId
        : incoming.subAgentThreadId,
    subAgentActivity: incoming.subAgentActivity.isEmpty
        ? previous.subAgentActivity
        : incoming.subAgentActivity,
    reasoningSummary: incoming.reasoningSummary.isEmpty
        ? previous.reasoningSummary
        : incoming.reasoningSummary,
    reasoningContent: incoming.reasoningContent.isEmpty
        ? previous.reasoningContent
        : incoming.reasoningContent,
    questions: incoming.questions.isEmpty
        ? previous.questions
        : incoming.questions,
  );
}

bool _isActiveCommandStatus(String status) => const <String>{
  'pending',
  'started',
  'running',
  'inProgress',
}.contains(status);

bool _isTerminalCommandStatus(String status) => const <String>{
  'completed',
  'failed',
  'errored',
  'error',
  'cancelled',
  'canceled',
  'interrupted',
  'aborted',
}.contains(status);

bool _isActiveSubAgentStatus(String status) => const <String>{
  'pendingInit',
  'running',
  'inProgress',
  'started',
  'interacted',
  'unknown',
}.contains(status);

bool _isTerminalSubAgentStatus(String status) => const <String>{
  'completed',
  'interrupted',
  'errored',
  'failed',
  'shutdown',
  'notFound',
}.contains(status);

String _strongerTerminalSubAgentStatus(String current, String next) {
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

bool _isBackgroundSubAgentLifecycleItem(Map<String, Object?> item) {
  final type = _string(item, const ['type']);
  if (type == 'collabAgentToolCall') return true;
  if (type != 'subAgentActivity') return false;
  return _string(item, const [
    'agentThreadId',
    'agent_thread_id',
    'subAgentThreadId',
    'sub_agent_thread_id',
  ]).isNotEmpty;
}

List<TimelineEntry> _applySubAgentStates(
  List<TimelineEntry> timeline,
  Map<String, Object?> collabItem,
  String turnId,
) {
  final rawStates = _map(
    collabItem['agentsStates'] ?? collabItem['agents_states'],
  );
  if (rawStates == null || rawStates.isEmpty) return timeline;
  final states = <String, String>{};
  for (final raw in rawStates.entries) {
    final status = _string(_map(raw.value), const ['status']);
    if (raw.key.isNotEmpty &&
        (_isActiveSubAgentStatus(status) ||
            _isTerminalSubAgentStatus(status))) {
      states[raw.key] = status;
    }
  }
  if (states.isEmpty) return timeline;
  var changed = false;
  final result = timeline
      .map((entry) {
        if (entry.kind != TimelineKind.subAgent ||
            (turnId.isNotEmpty && entry.turnId != turnId)) {
          return entry;
        }
        final status = states[entry.subAgentThreadId];
        if (status == null || status == entry.status) {
          return entry;
        }
        final mergedStatus = _mergeSubAgentStateStatus(entry.status, status);
        if (mergedStatus == entry.status) return entry;
        changed = true;
        return entry.copyWith(status: mergedStatus);
      })
      .toList(growable: false);
  return changed ? List<TimelineEntry>.unmodifiable(result) : timeline;
}

String _mergeSubAgentStateStatus(String current, String next) {
  if (_isActiveSubAgentStatus(current)) return next;
  if (!_isTerminalSubAgentStatus(current) || !_isTerminalSubAgentStatus(next)) {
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

List<TimelineEntry> _reduceTextDelta(
  List<TimelineEntry> timeline,
  Map<String, Object?> params, {
  required TimelineKind kind,
  required String title,
}) {
  final id = _string(params, const ['itemId', 'item_id']);
  if (id.isEmpty) return timeline;
  final turnId = _turnId(params);
  final existing = _findTimelineEntry(
    timeline,
    id: id,
    kind: kind,
    turnId: turnId,
  );
  final delta = _string(params, const ['delta']);
  final entry =
      (existing ??
              TimelineEntry(id: id, kind: kind, title: title, turnId: turnId))
          .copyWith(
            title: existing?.title.isNotEmpty == true ? existing!.title : title,
            text: _appendBounded(
              existing?.text ?? '',
              delta,
              codexMaxTimelineTextChars,
              codexTextTruncationMarker,
            ),
          );
  return _upsertTimeline(timeline, entry);
}

List<TimelineEntry> _reduceReasoningDelta(
  List<TimelineEntry> timeline,
  Map<String, Object?> params,
) {
  final id = _string(params, const ['itemId', 'item_id']);
  if (id.isEmpty) return timeline;
  final turnId = _turnId(params);
  final existing =
      _findTimelineEntry(
        timeline,
        id: id,
        kind: TimelineKind.reasoning,
        turnId: turnId,
      ) ??
      TimelineEntry(
        id: id,
        kind: TimelineKind.reasoning,
        title: '思考过程',
        turnId: turnId,
      );
  final summary = List<String>.of(existing.reasoningSummary);
  final content = List<String>.of(existing.reasoningContent);
  // The caller does not pass method in params, so infer the index fields and
  // update the summary for summary notifications; text deltas use contentIndex.
  final summaryIndex = _int(params, const ['summaryIndex', 'summary_index']);
  final contentIndex = _int(params, const ['contentIndex', 'content_index']);
  final delta = _string(params, const ['delta', 'text']);
  if (isCodexRawWebSearchPayload(delta)) return timeline;
  if (params.containsKey('summaryIndex') ||
      params.containsKey('summary_index')) {
    _appendIndexed(summary, summaryIndex, delta);
  } else if (params.containsKey('contentIndex') ||
      params.containsKey('content_index')) {
    _appendIndexed(content, contentIndex, delta);
  } else {
    _appendIndexed(summary, summary.length, delta);
  }
  final text = _bounded(
    [...summary, ...content].where((part) => part.isNotEmpty).join('\n'),
    codexMaxTimelineTextChars,
    codexTextTruncationMarker,
  );
  return _upsertTimeline(
    timeline,
    existing.copyWith(
      text: text,
      reasoningSummary: List<String>.unmodifiable(summary),
      reasoningContent: List<String>.unmodifiable(content),
    ),
  );
}

void _appendIndexed(List<String> values, int index, String delta) {
  if (index < 0 || index > 128) return;
  while (values.length <= index) {
    values.add('');
  }
  values[index] = _bounded(
    '${values[index]}$delta',
    codexMaxTimelineTextChars,
    codexTextTruncationMarker,
  );
}

TurnTiming? _startTiming(
  TurnTiming? current,
  String threadId,
  String? turnId,
  int now,
) {
  if (threadId.isEmpty) return current;
  if (current != null &&
      current.threadId == threadId &&
      current.completedAtMillis == null &&
      (turnId == null ||
          turnId.isEmpty ||
          current.turnId == null ||
          current.turnId!.isEmpty ||
          current.turnId == turnId)) {
    return current.copyWith(
      turnId: turnId == null || turnId.isEmpty ? current.turnId : turnId,
    );
  }
  return TurnTiming(
    threadId: threadId,
    turnId: turnId == '' ? null : turnId,
    startedAtMillis: now,
  );
}

TurnTiming? _completeTiming(
  TurnTiming? current,
  String threadId,
  String? turnId,
  int now, {
  required bool stopped,
}) {
  if (current == null ||
      current.threadId != threadId ||
      current.completedAtMillis != null) {
    return current;
  }
  return current.copyWith(
    turnId: turnId?.isEmpty == true ? current.turnId : turnId,
    completedAtMillis: now,
    stopped: current.stopped || stopped,
  );
}

bool _isStoppedStatus(String status) => switch (status.toLowerCase()) {
  'interrupted' || 'stopped' || 'aborted' || 'cancelled' || 'canceled' => true,
  _ => false,
};

bool _isSettledTurn(TurnTiming? timing, String threadId, String turnId) {
  if (timing == null ||
      timing.completedAtMillis == null ||
      timing.threadId != threadId ||
      turnId.isEmpty) {
    return false;
  }
  return timing.turnId?.trim() == turnId.trim();
}

ThreadGoal _parseGoal(Map<String, Object?> value, String fallbackThreadId) =>
    ThreadGoal(
      threadId: _string(value, const ['threadId', 'thread_id']).isEmpty
          ? fallbackThreadId
          : _string(value, const ['threadId', 'thread_id']),
      objective: _string(value, const ['objective', 'goal']),
      status: ThreadGoalStatus.fromWire(_string(value, const ['status'])),
      createdAt: _int(value, const ['createdAt', 'created_at']),
      updatedAt: _int(value, const ['updatedAt', 'updated_at']),
      timeUsedSeconds: _int(value, const [
        'timeUsedSeconds',
        'time_used_seconds',
      ]),
      tokensUsed: _int(value, const ['tokensUsed', 'tokens_used']),
      tokenBudget: _nullableInt(value, const ['tokenBudget', 'token_budget']),
    );

Map<String, Object?>? _map(Object? value) => value is Map
    ? <String, Object?>{
        for (final entry in value.entries)
          if (entry.key is String) entry.key as String: entry.value,
      }
    : null;

String _string(Map<String, Object?>? value, List<String> keys) {
  if (value == null) return '';
  for (final key in keys) {
    final candidate = value[key];
    if (candidate is String) return candidate;
    if (candidate is num || candidate is bool) return candidate.toString();
  }
  return '';
}

String _wireStatus(Object? value) {
  if (value is String) return value;
  return _string(_map(value), const ['type', 'status']);
}

int _int(Map<String, Object?>? value, List<String> keys) {
  if (value == null) return 0;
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

int? _nullableInt(Map<String, Object?> value, List<String> keys) {
  final result = _int(value, keys);
  return result == 0 && keys.every((key) => !value.containsKey(key))
      ? null
      : result;
}

String _appendBounded(String current, String delta, int limit, String marker) =>
    _bounded('$current$delta', limit, marker);

String _bounded(String value, int limit, String marker) {
  if (value.length <= limit) return value;
  final markerLength = marker.length < limit ? marker.length : limit;
  final contentLength = limit - markerLength;
  return '${value.substring(0, contentLength)}${marker.substring(0, markerLength)}';
}

extension on String {
  String ifEmpty(String Function() fallback) => isEmpty ? fallback() : this;
}
