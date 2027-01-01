import '../domain/models.dart';
import 'codex_retry_reason.dart';

const _retry = 'codex.retry';
const _failure = 'codex.failure';

bool isCodexRetry(TimelineEntry row) =>
    row.kind == TimelineKind.notice && row.status == _retry;

bool isCodexFailure(TimelineEntry row) =>
    row.kind == TimelineKind.notice && row.status == _failure;

// Command output, token counters and background tasks may all advance while
// the model connection is still retrying.
bool isCodexModelOutput(String method, Map<String, Object?> params) {
  if (method == 'item/started' || method == 'item/completed') {
    final item = params['item'];
    if (item is! Map || item['id'] is! String || item['id'] == '') return false;
    final type = item['type'];
    return type == 'agentMessage' ||
        (method == 'item/started' && type is String && type != 'userMessage');
  }
  if (method != 'item/agentMessage/delta' &&
      method != 'item/plan/delta' &&
      !method.startsWith('item/reasoning/')) {
    return false;
  }
  final id = params['itemId'] ?? params['item_id'];
  final delta = params['delta'];
  return id is String && id.isNotEmpty && delta is String && delta.isNotEmpty;
}

final _progress = RegExp(r'(\d{1,4})\s*/\s*(\d{1,4})');
final _privateDetail = RegExp(
  r'://|unexpected status|bearer\s|authorization|api[_-]?key|password|token\s*[:=]|\bsk-|[{}\r\n]',
  caseSensitive: false,
);

String codexTurnErrorText(Map<String, Object?> params, {required bool retry}) {
  final error = params['error'];
  final message =
      [params['message'], if (error is Map) error['message'] else error]
          .whereType<String>()
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .firstOrNull ??
      '';
  final reason = codexRetryReason(params);
  if (retry &&
      (message.isEmpty || message.toLowerCase().startsWith('reconnecting'))) {
    final match = _progress.firstMatch(message);
    final count = match == null ? '' : ' ${match[1]}/${match[2]}';
    return '正在重连$count\n${reason.isEmpty ? '上游暂未提供具体原因' : reason}';
  }
  if (isMissingPreviousResponse(reason)) return reason;
  // Preserve ordinary CLI messages. Raw transport errors can embed an entire
  // provider response or request URL, even in the final message itself.
  if (message.isEmpty ||
      message.length > 512 ||
      _privateDetail.hasMatch(message)) {
    if (reason.isNotEmpty) return reason;
    return retry ? '正在重连，暂时无法确定原因' : '请求失败，暂时无法确定原因';
  }
  return message;
}

TimelineEntry codexTurnNotice(
  String turnId,
  String text, {
  required bool retry,
}) => TimelineEntry(
  id: 'codex-error-$turnId',
  kind: TimelineKind.notice,
  turnId: turnId,
  turnStatus: retry ? 'inProgress' : 'failed',
  status: retry ? _retry : _failure,
  text: text,
);

List<TimelineEntry> clearCodexRetry(
  List<TimelineEntry> rows, {
  String? turnId,
}) {
  final i = rows.lastIndexWhere(
    (row) => isCodexRetry(row) && (turnId == null || row.turnId == turnId),
  );
  return i < 0 ? rows : (rows.toList()..removeAt(i));
}

List<TimelineEntry> putCodexTurnNotice(
  List<TimelineEntry> rows,
  TimelineEntry notice,
) {
  final index = rows.lastIndexWhere(
    (row) =>
        row.turnId == notice.turnId &&
        (isCodexRetry(row) || isCodexFailure(row)),
  );
  if (index < 0) return [...rows, notice];
  if (isCodexFailure(rows[index]) && isCodexRetry(notice)) return rows;
  return rows.toList()..[index] = notice;
}

// Error notifications are not items in the Codex history. Reattach them
// after the server page and cursor have been reconciled, never as anchors.
List<TimelineEntry> restoreCodexTurnNotices(
  List<TimelineEntry> rows,
  List<TimelineEntry> cached,
  String? activeTurnId,
) {
  final failures = {
    for (final entry in cached)
      if (isCodexFailure(entry)) entry.turnId: entry,
  };
  final retry = cached.reversed.where(isCodexRetry).firstOrNull;
  // Full history can already include cached notices, with the refreshed
  // turn's new status. Item pages normally omit them altogether.
  bool stale(TimelineEntry row) =>
      isCodexRetry(row) ||
      (isCodexFailure(row) &&
          (row.turnId == activeTurnId ||
              (row.turnStatus.isNotEmpty && row.turnStatus != 'failed')));
  var result = rows.any(stale)
      ? rows.where((row) => !stale(row)).toList()
      : rows;
  if (failures.isNotEmpty) {
    // Insert only after a matching turn still present in history. A rollback
    // or a successful turn must not bring a cached failure back to life.
    final last = <String, int>{};
    for (var i = 0; i < result.length; i++) {
      final entry = result[i];
      if (!failures.containsKey(entry.turnId)) continue;
      if (isCodexFailure(entry) ||
          entry.turnId == activeTurnId ||
          (entry.turnStatus.isNotEmpty && entry.turnStatus != 'failed')) {
        failures.remove(entry.turnId);
      } else {
        last[entry.turnId] = i;
      }
    }
    if (failures.isNotEmpty && last.isNotEmpty) {
      result = [
        for (var i = 0; i < result.length; i++) ...[
          result[i],
          if (last[result[i].turnId] == i &&
              failures.containsKey(result[i].turnId))
            failures[result[i].turnId]!,
        ],
      ];
    }
  }
  if (retry == null || retry.turnId != activeTurnId) return result;
  final previous = {
    for (final entry in cached)
      if (entry.turnId == activeTurnId) entry.id: entry,
  };
  for (final entry in result) {
    if (entry.turnId != activeTurnId) continue;
    if (entry.turnStatus.isNotEmpty && entry.turnStatus != 'inProgress') {
      return result;
    }
    if (entry.kind == TimelineKind.userMessage ||
        entry.kind == TimelineKind.notice) {
      continue;
    }
    final old = previous[entry.id];
    if (old == null || entry.text.length > old.text.length) return result;
  }
  return [...result, retry];
}
