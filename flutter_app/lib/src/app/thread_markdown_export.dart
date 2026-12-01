import '../agent/codex_protocol.dart';
import '../agent/remote_agent_client.dart';
import '../domain/models.dart';
import '../ui/work_content.dart' show normalizeTimelineEntriesForDisplay;

// Android's clipboard crosses Binder in UTF-16. Fail explicitly rather than
// copying an arbitrary prefix or retaining an unbounded transcript in memory.
const _maxMarkdownCodeUnits = 450 * 1024;
const _tooLarge = '对话内容过大，无法完整复制到系统剪贴板';

/// Exports visible conversation prose, not the diagnostic/tool transcript.
/// Each page is already chronological, but the cursor walks newest to oldest.
Future<String> exportThreadMarkdown({
  required String title,
  required String threadId,
  required Future<AgentSession> Function() readThread,
  required Future<AgentTurnsPage> Function(String cursor) readOlder,
  required Future<AgentHistoryDetails> Function(TimelineEntry entry)
  readDetails,
  required List<TimelineEntry> Function(List<TimelineEntry> entries) visible,
  required void Function() checkCurrent,
  required Iterable<TimelineEntry> Function() currentRestrictions,
}) async {
  void checkView(String view, bool possiblyClipped) {
    if (possiblyClipped) throw StateError('历史记录超出读取上限，无法完整复制对话');
    if (view != 'full' && view != 'items') {
      throw StateError('服务器只返回了历史摘要，无法完整复制对话');
    }
  }

  final pages = <List<(String, String)>>[];
  final messages = <(String, String), TimelineEntry>{};
  // Deferred preview IDs can differ from the native history item. Retain
  // their aliases so display restrictions also match after hydration.
  final previewIds = <(String, String), (String, String)>{};
  final visitedCursors = <String>{};
  var size = 0;
  bool collect(List<TimelineEntry> rows) {
    final filtered = visible(rows);
    final ids = <(String, String)>[];
    for (final row in filtered) {
      if (row.kind != TimelineKind.userMessage &&
          row.kind != TimelineKind.agentMessage) {
        continue;
      }
      final displayId = (row.turnId, row.id);
      final id = row.detailsItemId.isEmpty
          ? previewIds[displayId] ?? displayId
          : (row.turnId, row.detailsItemId);
      if (id != displayId) previewIds[displayId] = id;
      final previous = messages[id];
      // Pages can overlap. Keep the newest body, but never override a
      // server-side restriction (including one observed on an older page).
      if (previous == null) {
        ids.add(id);
        size += row.text.length + 12;
        if (size > _maxMarkdownCodeUnits) throw StateError(_tooLarge);
      }
      if (previous == null || isCodexRestrictedAnswer(row)) messages[id] = row;
    }
    if (ids.isNotEmpty) pages.add(ids);
    return filtered.length == rows.length;
  }

  checkCurrent();
  final session = await readThread();
  checkCurrent();
  if (session.thread.id != threadId) throw StateError('会话已切换，请重新复制');
  checkView(session.itemsView, session.possiblyClipped);
  var cursor = collect(session.timeline) ? session.nextTurnsCursor : null;
  while (cursor != null) {
    if (cursor.isEmpty || !visitedCursors.add(cursor)) {
      throw StateError('历史分页游标无效，无法完整复制对话');
    }
    final older = await readOlder(cursor);
    checkCurrent();
    checkView(older.itemsView, older.possiblyClipped);
    cursor = collect(older.timeline) ? older.nextCursor : null;
  }

  // Observe any newer restrictions shown on-screen; never request the
  // supposedly unrestricted body's details for a hidden answer.
  void protectVisibleAnswers() {
    for (final row in currentRestrictions()) {
      final displayId = (row.turnId, row.id);
      final id = previewIds[displayId] ?? displayId;
      if (isCodexRestrictedAnswer(row) &&
          messages[id]?.kind == TimelineKind.agentMessage) {
        messages[id] = row;
      }
    }
  }

  protectVisibleAnswers();
  for (final id in messages.keys) {
    final row = messages[id]!;
    if (row.detailsItemId.isEmpty || isCodexRestrictedAnswer(row)) continue;
    final details = await readDetails(row);
    checkCurrent();
    if (details.notifications.isNotEmpty) {
      throw StateError('消息在复制期间已更新，请重新复制');
    }
    checkView('full', details.possiblyClipped);
    final exact = details.timeline.where(
      (entry) =>
          entry.turnId == row.turnId &&
          entry.id == row.detailsItemId &&
          entry.kind == row.kind &&
          entry.detailsItemId.isEmpty,
    );
    if (exact.length != 1) throw StateError('未能读取完整的消息正文，请重新复制');
    final full = exact.single;
    size += full.text.length - row.text.length;
    if (size > _maxMarkdownCodeUnits) throw StateError(_tooLarge);
    messages[id] = full;
  }
  checkCurrent();
  protectVisibleAnswers();

  final buffer = StringBuffer(
    '# ${_label(title.trim().isEmpty ? '对话' : title)}',
  );
  var hasBody = false;
  for (final page in pages.reversed) {
    for (final id in page) {
      final row = messages[id]!;
      if (row.text.length >= codexMaxTimelineTextChars &&
          row.text.endsWith(codexTextTruncationMarker)) {
        throw StateError('消息正文超出读取上限，无法完整复制对话');
      }
      // Apply the exact same filters as the timeline after lazy hydration:
      // hidden provider thinking, compaction guidance and async reply envelopes.
      final display = normalizeTimelineEntriesForDisplay([row]);
      if (display.isEmpty) continue;
      final visible = display.single;
      final body = visible.text.trim().isEmpty && visible.questions.isNotEmpty
          ? visible.questions.map((q) => q.question).join('\n\n')
          : visible.text;
      if (body.trim().isEmpty && row.attachments.isEmpty) continue;
      hasBody = true;
      buffer.write(
        '\n\n## ${row.kind == TimelineKind.userMessage ? '用户' : '助手'}\n\n',
      );
      buffer.write(body); // Keep original fences, whitespace, links, etc.
      for (final attachment in row.attachments) {
        buffer.write('\n\n附件：${_label(attachment.name)}');
      }
      if (buffer.length > _maxMarkdownCodeUnits) throw StateError(_tooLarge);
    }
  }
  if (!hasBody) throw StateError('对话中没有可复制的消息');
  return buffer.toString();
}

String _label(String value) => value
    .replaceAll(RegExp(r'[\r\n]+'), ' ')
    .replaceAllMapped(RegExp(r'[\\`*_{}\[\]()<>#!|]'), (m) => '\\${m[0]}');
