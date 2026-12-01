import 'models.dart';

/// A local bookmark, not a server connection string or public share URL.
/// Codex/Claude UUIDs, OpenCode session IDs and local profile IDs use these
/// opaque ASCII identifiers. Never accept path escapes, credentials or URLs.
class ConversationDeepLink {
  const ConversationDeepLink({
    required this.profileId,
    required this.agent,
    required this.threadId,
  });

  final String profileId;
  final AgentKind agent;
  final String threadId;

  static final _format = RegExp(
    r'^asdb-agent://conversation/([a-zA-Z0-9_-]{1,128})/(codex|openCode|claudeCode)/([a-zA-Z0-9_-]{1,256})$',
  );

  Uri toUri() {
    final raw = 'asdb-agent://conversation/$profileId/${agent.name}/$threadId';
    if (tryParse(raw) == null) throw const FormatException('此会话 ID 不支持深度链接');
    return Uri.parse(raw);
  }

  static ConversationDeepLink? tryParse(String value) {
    if (value.length > 450) return null;
    final match = _format.firstMatch(value);
    if (match == null || match.end != value.length) return null;
    return ConversationDeepLink(
      profileId: match[1]!,
      agent: AgentKind.values.byName(match[2]!),
      threadId: match[3]!,
    );
  }
}
