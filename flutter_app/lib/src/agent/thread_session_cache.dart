import 'dart:collection';

import '../domain/models.dart';

class ThreadSessionSnapshot {
  ThreadSessionSnapshot({
    required this.thread,
    required List<TimelineEntry> timeline,
    required this.savedAtEpochMillis,
    this.nextTurnsCursor,
    this.reachedHistoryStart = false,
    this.tokenUsage,
  }) : timeline = List.unmodifiable(timeline);

  final AgentThread thread;
  final List<TimelineEntry> timeline;
  final int savedAtEpochMillis;
  final String? nextTurnsCursor;
  // A null cursor also occurs when the first row came from a live delta
  // after eviction. Only a server page can confirm the start of history.
  final bool reachedHistoryStart;
  bool get hasHistoryBoundary =>
      reachedHistoryStart || nextTurnsCursor?.isNotEmpty == true;
  final TokenUsage? tokenUsage;

  ThreadSessionSnapshot copyWith({TokenUsage? tokenUsage}) =>
      ThreadSessionSnapshot(
        thread: thread,
        timeline: timeline,
        savedAtEpochMillis: savedAtEpochMillis,
        nextTurnsCursor: nextTurnsCursor,
        reachedHistoryStart: reachedHistoryStart,
        tokenUsage: tokenUsage ?? this.tokenUsage,
      );
}

/// Per-server in-memory cache used to render a resumed thread immediately.
class ThreadSessionCache {
  ThreadSessionCache({
    this.maxEntries = defaultMaxEntries,
    this.ttl = defaultTtl,
    this.maxWeightChars = defaultMaxWeightChars,
    int Function()? nowEpochMillis,
  }) : _nowEpochMillis =
           nowEpochMillis ?? (() => DateTime.now().millisecondsSinceEpoch) {
    if (maxEntries < 1) throw ArgumentError.value(maxEntries, 'maxEntries');
    if (ttl <= Duration.zero) throw ArgumentError.value(ttl, 'ttl');
    if (maxWeightChars < 1) {
      throw ArgumentError.value(maxWeightChars, 'maxWeightChars');
    }
  }

  static const defaultMaxEntries = 8;
  static const defaultTtl = Duration(minutes: 30);
  static const defaultMaxWeightChars = 2 * 1024 * 1024;
  static const _contextUsageEntriesPerTranscript = 4;

  final int maxEntries;
  final Duration ttl;
  final int maxWeightChars;
  final int Function() _nowEpochMillis;
  final LinkedHashMap<String, _WeightedSnapshot> _entries = LinkedHashMap();
  final LinkedHashMap<String, TokenUsage> _contextUsages = LinkedHashMap();
  int _currentWeightChars = 0;
  int _invalidationRevision = 0;

  /// A removed transcript can be rebuilt from only live deltas. It must then
  /// be revalidated before it can be reused as complete history.
  int get invalidationRevision => _invalidationRevision;

  int get length => _entries.length;

  ThreadSessionSnapshot? get(String threadId) {
    final weighted = _touch(_entries, threadId);
    final snapshot = weighted?.snapshot;
    if (snapshot == null) return null;
    if (_nowEpochMillis() - snapshot.savedAtEpochMillis > ttl.inMilliseconds) {
      return null;
    }
    return _withLatestContextUsage(snapshot, threadId);
  }

  /// Returns an expired snapshot too, for a timeout fallback while reconnecting.
  ThreadSessionSnapshot? getStale(String threadId) {
    final snapshot = _touch(_entries, threadId)?.snapshot;
    return snapshot == null
        ? null
        : _withLatestContextUsage(snapshot, threadId);
  }

  TokenUsage? contextUsage(String threadId) => _touch(_contextUsages, threadId);

  void put(
    AgentThread thread,
    List<TimelineEntry> timeline, {
    String? nextTurnsCursor,
    bool? reachedHistoryStart,
    TokenUsage? tokenUsage,
  }) {
    if (tokenUsage?.hasKnownContextWindow ?? false) {
      _contextUsages.remove(thread.id);
      _contextUsages[thread.id] = tokenUsage!;
      while (_contextUsages.length > _maxContextUsageEntries) {
        _contextUsages.remove(_contextUsages.keys.first);
      }
    }

    final weight = _snapshotWeight(thread, timeline, nextTurnsCursor);
    if (weight > maxWeightChars) {
      _removeSnapshot(thread.id);
      return;
    }

    // Incremental updates carry the existing boundary forward. A cache miss
    // cannot inherit a previous snapshot's proof, even for the same thread.
    final atStart =
        nextTurnsCursor == null &&
        (reachedHistoryStart ??
            _entries[thread.id]?.snapshot.reachedHistoryStart ??
            false);
    _removeSnapshot(thread.id, invalidate: false);
    final snapshot = ThreadSessionSnapshot(
      thread: thread,
      timeline: timeline,
      savedAtEpochMillis: _nowEpochMillis(),
      nextTurnsCursor: nextTurnsCursor,
      reachedHistoryStart: atStart,
      tokenUsage: _touch(_contextUsages, thread.id),
    );
    _entries[thread.id] = _WeightedSnapshot(snapshot, weight);
    _currentWeightChars += weight;
    while (_entries.length > maxEntries ||
        _currentWeightChars > maxWeightChars) {
      _removeSnapshot(_entries.keys.first);
    }
  }

  void remove(String threadId) {
    _removeSnapshot(threadId);
    _contextUsages.remove(threadId);
  }

  /// Marks a completed child thread in every retained parent transcript.
  ///
  /// Child turns are delivered on their own thread, so their terminal event
  /// would otherwise wait for the parent turn to end before its cached
  /// collaborator rows are refreshed.
  bool updateSubAgentStatus(
    String subAgentThreadId,
    String status, {
    bool allowRestart = false,
  }) {
    final childId = subAgentThreadId.trim();
    final nextStatus = status.trim();
    if (childId.isEmpty || nextStatus.isEmpty || _entries.isEmpty) return false;

    var changed = false;
    for (final entry in _entries.entries.toList(growable: false)) {
      final snapshot = entry.value.snapshot;
      // Only the latest parent turn reflects this live child run. A later
      // result must not rewrite earlier completed/failed tasks in history.
      String? latestParentTurn;
      for (final item in snapshot.timeline.reversed) {
        if (item.kind == TimelineKind.subAgent &&
            item.subAgentThreadId == childId) {
          latestParentTurn = item.turnId;
          break;
        }
      }
      if (latestParentTurn == null) continue;
      var timelineChanged = false;
      final timeline = snapshot.timeline
          .map((item) {
            if (item.kind != TimelineKind.subAgent ||
                item.subAgentThreadId != childId ||
                item.turnId != latestParentTurn ||
                item.status == nextStatus) {
              return item;
            }
            final currentStatus = item.status.trim();
            final mergedStatus =
                allowRestart && _isActiveSubAgentStatus(nextStatus)
                ? nextStatus
                : _mergeCachedSubAgentStatus(currentStatus, nextStatus);
            if (mergedStatus == currentStatus) return item;
            timelineChanged = true;
            return item.copyWith(status: mergedStatus);
          })
          .toList(growable: false);
      if (!timelineChanged) continue;

      final replacement = ThreadSessionSnapshot(
        thread: snapshot.thread,
        timeline: timeline,
        savedAtEpochMillis: snapshot.savedAtEpochMillis,
        nextTurnsCursor: snapshot.nextTurnsCursor,
        reachedHistoryStart: snapshot.reachedHistoryStart,
        tokenUsage: snapshot.tokenUsage,
      );
      final nextWeight = _snapshotWeight(
        replacement.thread,
        replacement.timeline,
        replacement.nextTurnsCursor,
      );
      _entries[entry.key] = _WeightedSnapshot(replacement, nextWeight);
      _currentWeightChars += nextWeight - entry.value.weightChars;
      changed = true;
    }
    while (_entries.length > maxEntries ||
        _currentWeightChars > maxWeightChars) {
      _removeSnapshot(_entries.keys.first);
    }
    return changed;
  }

  String _mergeCachedSubAgentStatus(String current, String next) {
    if (_isActiveSubAgentStatus(current)) return next;
    if (!_isTerminalSubAgentStatus(current) ||
        !_isTerminalSubAgentStatus(next)) {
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

  bool _isTerminalSubAgentStatus(String status) => const <String>{
    'completed',
    'interrupted',
    'errored',
    'failed',
    'shutdown',
    'notFound',
  }.contains(status);

  void clear() {
    _invalidationRevision++;
    _entries.clear();
    _contextUsages.clear();
    _currentWeightChars = 0;
  }

  int get _maxContextUsageEntries =>
      maxEntries * _contextUsageEntriesPerTranscript;

  ThreadSessionSnapshot _withLatestContextUsage(
    ThreadSessionSnapshot snapshot,
    String threadId,
  ) {
    final latest = _touch(_contextUsages, threadId);
    return latest == null || latest == snapshot.tokenUsage
        ? snapshot
        : snapshot.copyWith(tokenUsage: latest);
  }

  void _removeSnapshot(String threadId, {bool invalidate = true}) {
    final removed = _entries.remove(threadId);
    if (removed != null) {
      _currentWeightChars -= removed.weightChars;
      if (invalidate) _invalidationRevision++;
    }
  }

  int _snapshotWeight(
    AgentThread thread,
    List<TimelineEntry> timeline,
    String? nextTurnsCursor,
  ) {
    var result =
        thread.id.length +
        thread.title.length +
        thread.preview.length +
        thread.cwd.length +
        thread.source.length +
        thread.modelProvider.length +
        thread.status.length +
        thread.cliVersion.length +
        (thread.activeTurnId?.length ?? 0) +
        (nextTurnsCursor?.length ?? 0);
    result += estimateTimelineWeightChars(timeline);
    return result;
  }
}

class _WeightedSnapshot {
  const _WeightedSnapshot(this.snapshot, this.weightChars);

  final ThreadSessionSnapshot snapshot;
  final int weightChars;
}

V? _touch<V>(LinkedHashMap<String, V> values, String key) {
  final value = values.remove(key);
  if (value != null) values[key] = value;
  return value;
}

bool _isActiveSubAgentStatus(String status) => const <String>{
  'pendingInit',
  'running',
  'inProgress',
  'started',
  'interacted',
  'unknown',
}.contains(status);

int estimateTimelineWeightChars(List<TimelineEntry> timeline) {
  var result = 0;
  for (final entry in timeline) {
    result +=
        entry.id.length +
        entry.title.length +
        entry.text.length +
        entry.status.length +
        entry.command.length +
        (entry.commandAction?.target.length ?? 0) +
        (entry.commandAction?.query.length ?? 0) +
        entry.cwd.length +
        entry.output.length +
        entry.turnId.length +
        entry.turnStatus.length +
        entry.agentMessagePhase.length +
        entry.detailsItemId.length +
        entry.toolServer.length +
        entry.toolArguments.length +
        entry.subAgentPath.length +
        entry.subAgentThreadId.length +
        entry.subAgentActivity.length;
    for (final value in entry.toolImageDataUris) {
      result += value.length;
    }
    for (final value in entry.reasoningSummary) {
      result += value.length;
    }
    for (final value in entry.reasoningContent) {
      result += value.length;
    }
    for (final change in entry.changes) {
      result += change.path.length + change.kind.length + change.diff.length;
    }
    for (final attachment in entry.attachments) {
      result +=
          attachment.name.length +
          attachment.remotePath.length +
          attachment.mimeType.length;
    }
    for (final question in entry.questions) {
      result +=
          question.id.length +
          question.header.length +
          question.question.length;
      for (final option in question.options) {
        result += option.label.length + option.description.length;
      }
    }
  }
  return result;
}
