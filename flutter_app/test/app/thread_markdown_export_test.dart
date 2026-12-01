import 'package:flutter_test/flutter_test.dart';
import 'package:codex_remote/src/agent/codex_protocol.dart';
import 'package:codex_remote/src/agent/remote_agent_client.dart';
import 'package:codex_remote/src/app/thread_markdown_export.dart';
import 'package:codex_remote/src/domain/models.dart';

const thread = AgentThread(id: 't', title: '演示');
const question = TimelineEntry(
  id: 'u',
  kind: TimelineKind.userMessage,
  text: '第一问',
  turnId: 'one',
);
const reply = TimelineEntry(
  id: 'a',
  kind: TimelineKind.agentMessage,
  text: '部分预览',
  turnId: 'one',
  detailsItemId: 'a',
);
const last = TimelineEntry(
  id: 'a',
  kind: TimelineKind.agentMessage,
  text: '最后的回复',
  turnId: 'two',
);
const ignored = TimelineEntry(
  id: 'log',
  kind: TimelineKind.reasoning,
  text: '私有工具日志',
  detailsItemId: 'log',
  turnId: 'one',
);

Future<String> runExport(
  AgentSession session, {
  Future<AgentTurnsPage> Function(String)? older,
  Future<AgentHistoryDetails> Function(TimelineEntry)? details,
  void Function()? check,
  List<TimelineEntry> Function(List<TimelineEntry>)? visible,
  Iterable<TimelineEntry> Function()? restricted,
}) => exportThreadMarkdown(
  title: thread.title,
  threadId: thread.id,
  readThread: () async => session,
  readOlder: older ?? (_) => fail('不应读取分页'),
  readDetails: details ?? (_) => fail('不应读取详情'),
  visible: visible ?? (rows) => rows,
  checkCurrent: check ?? () {},
  currentRestrictions: restricted ?? () => [],
);

void main() {
  test('按时间拼接完整页面，展开正文，保留格式，不复制附件路径或工具', () async {
    const body =
        '  缩进  \n\n```c\nputs("Hello");\n```\n- [链接](https://example.com)';
    final secondQuestion = question.copyWith(
      turnId: 'two',
      text: '',
      attachments: [
        const MessageAttachment(name: '图.png', remotePath: '/private/img.png'),
      ],
    );
    final cursors = <String>[];
    final result = await runExport(
      AgentSession(
        thread: thread,
        timeline: [secondQuestion, last],
        nextTurnsCursor: 'p1',
        itemsView: 'items',
      ),
      older: (cursor) async {
        cursors.add(cursor);
        return cursor == 'p1'
            ? AgentTurnsPage(
                timeline: [reply, ignored, secondQuestion],
                nextCursor: 'p2',
              )
            : const AgentTurnsPage(timeline: [question, reply]);
      },
      details: (entry) async {
        expect(entry, reply);
        return AgentHistoryDetails([
          reply.copyWith(text: body, detailsItemId: ''),
        ]);
      },
    );
    expect(cursors, ['p1', 'p2']);
    expect(
      result,
      '# 演示\n\n## 用户\n\n第一问\n\n## 助手\n\n$body'
      '\n\n## 用户\n\n\n\n附件：图.png\n\n## 助手\n\n最后的回复',
    );
  });

  test('给不可见的 AI 消息保留提示且不读取预览详情', () async {
    final hidden = CodexPayloadParser.parseItem({
      'id': 'a',
      'type': 'agentMessage',
      'text': '不应复制',
      'moderation': {
        'display': {'mode': 'hide', 'version': 1},
      },
    }, turnId: 'one')!;
    final session = AgentSession(
      thread: thread,
      timeline: [reply],
      nextTurnsCursor: 'p',
    );
    final result = await runExport(
      session,
      older: (_) async => AgentTurnsPage(timeline: [question, hidden]),
    );
    expect(result, contains(hidden.text));
    expect(result, isNot(contains('部分预览')));
    final visibleRestriction = await runExport(
      const AgentSession(thread: thread, timeline: [reply]),
      restricted: () => [hidden],
    );
    expect(visibleRestriction, contains(hidden.text));
  });

  test(
    'projected row uses native detail identity and deduplicates a full overlap',
    () async {
      final preview = reply.copyWith(
        id: 'local-preview',
        detailsItemId: 'native-id',
      );
      final body = reply.copyWith(
        id: 'native-id',
        detailsItemId: '',
        text: '**完整回复**',
      );
      final result = await runExport(
        AgentSession(thread: thread, timeline: [preview], nextTurnsCursor: 'p'),
        older: (_) async => AgentTurnsPage(timeline: [question, body]),
        details: (_) async => AgentHistoryDetails([body]),
      );
      expect(result, '# 演示\n\n## 用户\n\n第一问\n\n## 助手\n\n**完整回复**');
    },
  );

  test(
    'a hidden aliased reply stays hidden and a changing detail aborts export',
    () async {
      final preview = reply.copyWith(
        id: 'local-preview',
        detailsItemId: 'native-id',
      );
      final body = reply.copyWith(
        id: 'native-id',
        detailsItemId: '',
        text: '旧正文',
      );
      final hidden = CodexPayloadParser.parseItem({
        'id': 'local-preview',
        'type': 'agentMessage',
        'moderation': {
          'display': {'mode': 'hide', 'version': 1},
        },
      }, turnId: 'one')!;
      final session = AgentSession(thread: thread, timeline: [preview]);
      var restrictionArrived = false;
      final result = await runExport(
        session,
        details: (_) async {
          restrictionArrived = true;
          return AgentHistoryDetails([body]);
        },
        restricted: () => restrictionArrived ? [hidden] : [],
      );
      expect(result, contains(hidden.text));
      expect(result, isNot(contains(body.text)));
      await expectLater(
        runExport(
          session,
          details: (_) async => AgentHistoryDetails(
            [body],
            notifications: const [
              CodexRpcNotification(
                generation: 1,
                method: 'item/completed',
                params: {},
                raw: {},
                isKnown: true,
              ),
            ],
          ),
        ),
        throwsStateError,
      );
    },
  );

  test('只复制子会话自己的消息，在父历史边界停止', () async {
    final result = await runExport(
      AgentSession(
        thread: thread,
        timeline: [question, last],
        nextTurnsCursor: 'parent',
      ),
      visible: (rows) => rows.where((e) => e.turnId == 'two').toList(),
    );
    expect(result, '# 演示\n\n## 助手\n\n最后的回复');
  });

  test('仅复制可见文字，排除内嵌的思考草稿和压缩提示', () async {
    final result = await runExport(
      AgentSession(
        thread: thread,
        timeline: [
          last.copyWith(text: '<think>草稿</think>**公开回复**'),
          last.copyWith(
            id: 'compact',
            text: 'model to be less accurate; start a new thread',
          ),
          last.copyWith(
            id: 'question',
            text: '',
            questions: [
              const InputQuestion(id: 'q', header: '选择', question: '选择哪个？'),
            ],
          ),
        ],
      ),
    );
    expect(result, '# 演示\n\n## 助手\n\n**公开回复**\n\n## 助手\n\n选择哪个？');
  });

  test('源会话、游标、中途降级的页面和详情都要验证', () async {
    for (final run in [
      () => runExport(
        AgentSession(
          thread: thread.copyWith(id: 'other'),
          timeline: [last],
        ),
      ),
      () => runExport(
        const AgentSession(
          thread: thread,
          timeline: [last],
          itemsView: 'notLoaded',
        ),
      ),
      () => runExport(
        const AgentSession(
          thread: thread,
          timeline: [last],
          nextTurnsCursor: 'x',
        ),
        older: (_) async =>
            const AgentTurnsPage(timeline: [], itemsView: 'summary'),
      ),
      () => runExport(
        const AgentSession(
          thread: thread,
          timeline: [last],
          nextTurnsCursor: 'x',
        ),
        older: (_) async => const AgentTurnsPage(timeline: [], nextCursor: 'x'),
      ),
      () => runExport(
        const AgentSession(thread: thread, timeline: [reply]),
        details: (_) async => const AgentHistoryDetails([last]),
      ),
      () => runExport(const AgentSession(thread: thread, timeline: [ignored])),
    ]) {
      await expectLater(run(), throwsStateError);
    }
  });

  test('旧版返回过多轮、过多消息或附件块时拒绝残缺历史', () async {
    final longTurns = List.generate(
      1025,
      (i) => {
        'id': 'turn-$i',
        'items': [
          {'type': 'agentMessage', 'id': 'a', 'text': '正文'},
        ],
      },
    );
    final snapshot = CodexPayloadParser.parseResumedThread({
      'thread': {'id': 't', 'turns': longTurns},
    })!;
    expect(snapshot.possiblyClipped, true);
    expect(snapshot.timeline, isNotEmpty);
    await expectLater(
      runExport(
        AgentSession(
          thread: thread,
          timeline: snapshot.timeline,
          possiblyClipped: snapshot.possiblyClipped,
        ),
      ),
      throwsStateError,
    );
    final manyParts = List.filled(4097, {'type': 'text', 'text': 'part'});
    final page = CodexPayloadParser.parseTurnsPage({
      'data': [
        {
          'id': 'one',
          'items': [
            {'type': 'userMessage', 'id': 'u', 'content': manyParts},
          ],
        },
      ],
    });
    expect(page.possiblyClipped, true);
    await expectLater(
      runExport(
        const AgentSession(
          thread: thread,
          timeline: [last],
          nextTurnsCursor: 'p',
        ),
        older: (_) async => AgentTurnsPage(
          timeline: page.timeline,
          possiblyClipped: page.possiblyClipped,
        ),
      ),
      throwsStateError,
    );
    await expectLater(
      runExport(
        const AgentSession(thread: thread, timeline: [reply]),
        details: (_) async => AgentHistoryDetails([
          reply.copyWith(detailsItemId: ''),
        ], possiblyClipped: true),
      ),
      throwsStateError,
    );
  });

  test('换页后不再读取详情；过大或被截断的正文不能冒充完整导出', () async {
    var onSamePage = true;
    await expectLater(
      runExport(
        const AgentSession(
          thread: thread,
          timeline: [reply],
          nextTurnsCursor: 'older',
        ),
        older: (_) async {
          onSamePage = false;
          return const AgentTurnsPage(timeline: [question]);
        },
        check: () {
          if (!onSamePage) throw StateError('已切换');
        },
      ),
      throwsStateError,
    );
    for (final body in [
      'x' * (500 * 1024),
      'x' * (codexMaxTimelineTextChars - codexTextTruncationMarker.length) +
          codexTextTruncationMarker,
    ]) {
      await expectLater(
        runExport(
          AgentSession(
            thread: thread,
            timeline: [last.copyWith(text: body)],
          ),
        ),
        throwsStateError,
      );
    }
  });
}
