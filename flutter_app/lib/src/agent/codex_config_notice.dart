import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../domain/models.dart';
import 'codex_protocol.dart';

// The config loader reports this summary on initialization and again when
// opening threads. Other advisories, deprecations and errors are independent.
final _ignoredSettings = RegExp(
  r'^Codex is ignoring [0-9]+ unrecognized configuration settings?\.',
);
final _oldNoticeId = RegExp(r'^notice-[0-9]+$');

String? codexConfigNoticeMessage(CodexRpcNotification note) {
  final Object? raw = switch (note.method) {
    'warning' => note.params['message'],
    'configWarning' => note.params['summary'],
    _ => null,
  };
  if (raw is! String || !_ignoredSettings.hasMatch(raw.trimLeft())) return null;
  final details = note.method == 'configWarning'
      ? note.params['details']
      : null;
  if (details is String && details.trim().isNotEmpty) {
    return '${raw.trim()}\n${details.trim()}';
  }
  return raw.trim();
}

// Store a stable fingerprint, never the user's config paths or settings. The
// order and indentation of the reported keys do not change which config is
// being ignored. Keep the path and key on each line intact.
String codexConfigNoticeDigest(String text) {
  final lines = const LineSplitter()
      .convert(text)
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  final entries = lines.skip(1).toList()..sort();
  final canonical = [if (lines.isNotEmpty) lines.first, ...entries].join('\n');
  return sha256.convert(utf8.encode(canonical)).toString();
}

/// Old clients used time-based notice IDs and saved these advisories into the
/// displayed thread. Never interpret a quoted user/assistant/tool message or
/// a server-owned history item as a legacy warning.
List<TimelineEntry> stripLegacyCodexConfigNotices(List<TimelineEntry> rows) {
  bool isLegacy(TimelineEntry row) =>
      row.kind == TimelineKind.notice &&
      row.title.isEmpty &&
      row.turnId.isEmpty &&
      _oldNoticeId.hasMatch(row.id) &&
      _ignoredSettings.hasMatch(row.text.trimLeft());
  final first = rows.indexWhere(isLegacy);
  if (first < 0) return rows;
  return List.unmodifiable([
    ...rows.take(first),
    for (var i = first + 1; i < rows.length; i++)
      if (!isLegacy(rows[i])) rows[i],
  ]);
}
