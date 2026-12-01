import 'package:codex_remote/src/domain/conversation_deep_link.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/platform/conversation_link_bridge.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'local conversation bookmarks roundtrip without remote connection details',
    () {
      for (final agent in AgentKind.values) {
        final link = ConversationDeepLink(
          profileId: 'agent-local-linux',
          agent: agent,
          threadId: 'ses_123-abc',
        );
        final raw = link.toUri().toString();
        expect(
          raw,
          'asdb-agent://conversation/agent-local-linux/${agent.name}/ses_123-abc',
        );
        final parsed = ConversationDeepLink.tryParse(raw)!;
        expect(parsed.profileId, link.profileId);
        expect(parsed.agent, agent);
        expect(parsed.threadId, link.threadId);
      }
    },
  );

  test(
    'rejects foreign hosts, unsafe path segments, credentials, queries and fragments',
    () {
      const valid = 'asdb-agent://conversation/p/codex/t';
      for (final bad in [
        'https://conversation/p/codex/t',
        'asdb-agent://u@conversation/p/codex/t',
        'asdb-agent://conversation:42/p/codex/t',
        'asdb-agent://other/p/codex/t',
        'asdb-agent://conversation//codex/t',
        'asdb-agent://conversation/p/x/t',
        '$valid/',
        '$valid/extra',
        '$valid?key=x',
        '$valid#x',
        '$valid\n',
        'asdb-agent://conversation/%2F/codex/t',
        'asdb-agent://conversation/p/codex/..',
        'asdb-agent://conversation/p/codex/a%2fb',
        '$valid${'x' * 256}',
      ]) {
        expect(ConversationDeepLink.tryParse(bad), isNull);
      }
      expect(
        const ConversationDeepLink(
          profileId: 'bad/id',
          agent: AgentKind.codex,
          threadId: 't',
        ).toUri,
        throwsFormatException,
      );
    },
  );

  testWidgets('consumes native cold/warm intents once and detaches listener', (
    tester,
  ) async {
    const channel = MethodChannel('test/conversation-links');
    final messenger = tester.binding.defaultBinaryMessenger;
    String? pending = 'cold';
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'takePending');
      final next = pending;
      pending = null;
      return next;
    });
    final received = <String>[];
    final bridge = ConversationLinkBridge(channel)
      ..start(received.add);
    await tester.pump();
    expect(received, ['cold']);
    Future<void> signal() => messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(const MethodCall('available')),
      (_) {},
    );
    pending = 'warm';
    await signal();
    await signal();
    await tester.pump();
    expect(received, ['cold', 'warm']);
    bridge.stop();
    pending = 'detached';
    await signal();
    expect(received, ['cold', 'warm']);
    messenger.setMockMethodCallHandler(channel, null);
  });
}
