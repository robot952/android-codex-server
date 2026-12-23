import 'dart:async';

import 'package:codex_remote/src/app/app_controller.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/persistence/profile_store.dart';
import 'package:codex_remote/src/ssh/server_connection_manager.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:codex_remote/src/ui/work_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Store implements ProfileStore {
  @override
  Future<StoredProfiles> load() async => const StoredProfiles();

  @override
  Future<void> save(StoredProfiles profiles) async {}
}

class _ForkController extends AppController {
  _ForkController(ServerConnectionManager manager) : super(_Store(), manager);

  final forked = <String>[];
  final edited = <(String, String)>[];
  bool acceptEdit = true;
  Completer<bool>? pendingEdit;
  Completer<String?>? pendingCopy;
  @override
  Future<String?> textForCopyAtTurn(String turnId) =>
      pendingCopy?.future ?? super.textForCopyAtTurn(turnId);

  void show(AppUiState value) => state = value;

  // This fixture models a runtime that advertises native fork support. The
  // protocol capability probe itself is covered by the transport tests.
  @override
  bool get supportsActiveThreadFork =>
      state.activeAgent == AgentKind.codex && !state.isThreadReadOnly;

  @override
  bool canForkAtTurn(String turnId) =>
      supportsActiveThreadFork && isCompletedTurn(turnId) && !state.running;

  @override
  Future<void> forkAtTurn(String turnId) async => forked.add(turnId);

  @override
  bool canEditUserMessage(TimelineEntry entry) =>
      supportsActiveThreadFork &&
      !state.running &&
      entry.kind == TimelineKind.userMessage &&
      entry.detailsItemId.isEmpty &&
      (entry.text.trim().isNotEmpty || entry.attachments.isNotEmpty);

  @override
  Future<bool> editUserMessage(TimelineEntry entry, String text) async {
    edited.add((entry.id, text));
    if (pendingEdit case final pending?) return pending.future;
    if (!acceptEdit) return false;
    show(state.copyWith(timeline: [entry.copyWith(text: text)]));
    return true;
  }
}

const _thread = AgentThread(id: 'source', title: '原对话');
const _source = AppUiState(
  screen: AppScreen.work,
  selectedProfileId: 'server',
  activeThread: _thread,
  activeAgentCapabilities: AgentCapabilities.codex,
  olderTurnsCursor: 'older',
  timeline: [
    // A partial page may omit the user's first message for this turn.
    TimelineEntry(
      id: 'tool',
      turnId: 't1',
      turnStatus: 'completed',
      kind: TimelineKind.command,
      command: 'pwd',
      status: 'completed',
    ),
    TimelineEntry(
      id: 'reply',
      turnId: 't1',
      turnStatus: 'completed',
      kind: TimelineKind.agentMessage,
      text: '第一轮结尾',
    ),
    TimelineEntry(
      id: 'reply2',
      turnId: 't2',
      turnStatus: 'completed',
      kind: TimelineKind.agentMessage,
      text: '第二轮结尾',
    ),
    TimelineEntry(
      id: 'fail',
      turnId: 't3',
      turnStatus: 'failed',
      kind: TimelineKind.notice,
      text: '失败',
    ),
    TimelineEntry(
      id: 'stop',
      turnId: 't4',
      turnStatus: 'interrupted',
      kind: TimelineKind.notice,
      text: '中断',
    ),
    TimelineEntry(
      id: 'unknown',
      turnId: 't5',
      status: 'completed',
      kind: TimelineKind.agentMessage,
      text: '只有条目完成',
    ),
  ],
);

Future<_ForkController> _pump(WidgetTester tester, AppUiState value) async {
  final manager = ServerConnectionManager();
  final controller = _ForkController(manager);
  addTearDown(manager.close);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [appControllerProvider.overrideWith((_) => controller)],
      child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
    ),
  );
  await tester.pump();
  controller.show(value);
  await tester.pumpAndSettle();
  return controller;
}

void main() => runTurnForkTests();

void runTurnForkTests({bool onDevice = false}) {
  testWidgets('editing a past user message is cancellable and restarts there', (
    tester,
  ) async {
    const user = TimelineEntry(
      id: 'editable-user',
      kind: TimelineKind.userMessage,
      turnId: 't1',
      text: '原来的问题',
      attachments: [
        MessageAttachment(
          name: '原图.png',
          remotePath: '/tmp/原图.png',
          mimeType: 'image/png',
        ),
      ],
    );
    final controller = await _pump(
      tester,
      _source.copyWith(
        composerDraft: '未发送的草稿',
        timeline: [user, _source.timeline[1], _source.timeline[2]],
      ),
    );
    final edit = find.byKey(const Key('edit-user-message-editable-user'));
    expect(edit, findsOneWidget);
    _stubClipboardUnlessOnDevice(tester, onDevice);
    final copy = find.byKey(const Key('copy-user-message-editable-user'));
    final bubble = find.byKey(const Key('user-message-card-editable-user'));
    expect(
      tester.getTopLeft(edit).dy,
      closeTo(tester.getBottomLeft(bubble).dy, 1),
    );
    expect(tester.getCenter(copy).dy, tester.getCenter(edit).dy);
    expect(tester.getTopRight(copy).dx, closeTo(tester.getTopLeft(edit).dx, 1));
    expect(find.text('未发送的草稿'), findsOneWidget);
    expect(
      find.byKey(const Key('edit-user-message-input-editable-user')),
      findsNothing,
    );
    expect(find.text('原图.png'), findsOneWidget);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect((await Clipboard.getData(Clipboard.kTextPlain))?.text, user.text);
    expect(controller.edited, isEmpty);

    await tester.tap(edit);
    await tester.pumpAndSettle();
    expect(find.text('发送后会清除这条消息之后的对话，不会还原文件。'), findsOneWidget);
    expect(find.text('未发送的草稿'), findsNothing);
    expect(find.text('原来的问题'), findsOneWidget);
    expect(find.byIcon(Icons.image_outlined), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('edit-user-message-input-editable-user')),
      '取消前的修改',
    );
    expect(find.text('第二轮结尾'), findsOneWidget);
    expect(find.text('原图.png'), findsOneWidget);

    await tester.tap(
      find.byKey(const Key('edit-user-message-cancel-editable-user')),
    );
    await tester.pumpAndSettle();
    expect(find.text('原来的问题'), findsOneWidget);
    expect(find.text('第二轮结尾'), findsOneWidget);
    expect(controller.edited, isEmpty);
    expect(find.text('未发送的草稿'), findsOneWidget);

    controller.acceptEdit = false;
    await tester.tap(edit);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('edit-user-message-input-editable-user')),
      '第一次重试',
    );
    await tester.tap(
      find.byKey(const Key('edit-user-message-send-editable-user')),
    );
    await tester.pumpAndSettle();
    expect(find.text('发送未完成，可重试或取消'), findsOneWidget);
    expect(find.text('第二轮结尾'), findsOneWidget);
    expect(controller.edited, [('editable-user', '第一次重试')]);

    controller.acceptEdit = true;
    await tester.enterText(
      find.byKey(const Key('edit-user-message-input-editable-user')),
      '从这里重新开始',
    );
    await tester.tap(
      find.byKey(const Key('edit-user-message-send-editable-user')),
    );
    await tester.pumpAndSettle();
    expect(controller.edited.last, ('editable-user', '从这里重新开始'));
    expect(find.text('原图.png'), findsOneWidget);
    expect(find.text('未发送的草稿'), findsOneWidget);
    expect(find.text('从这里重新开始'), findsOneWidget);
    expect(find.text('第二轮结尾'), findsNothing);
    expect(
      find.byKey(const Key('edit-user-message-input-editable-user')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'image-only history permits added text and keeps actions above the IME',
    (tester) async {
      if (!onDevice) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(320, 760);
        tester.platformDispatcher.textScaleFactorTestValue = 1.5;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      }
      const photo = TimelineEntry(
        id: 'photo',
        kind: TimelineKind.userMessage,
        turnId: 't1',
        attachments: [
          MessageAttachment(
            name: '实拍图.png',
            remotePath: '/tmp/实拍图.png',
            mimeType: 'image/png',
          ),
        ],
      );
      final controller = await _pump(
        tester,
        _source.copyWith(timeline: [photo, _source.timeline[1]]),
      );
      await tester.tap(find.byKey(const Key('edit-user-message-photo')));
      await tester.pumpAndSettle();
      if (!onDevice) {
        tester.view.viewInsets = const FakeViewPadding(bottom: 260);
        await tester.pumpAndSettle();
      }
      final send = find.byKey(const Key('edit-user-message-send-photo'));
      final field = find.byKey(const Key('edit-user-message-input-photo'));
      expect(tester.widget<FilledButton>(send).onPressed, isNull);
      expect(find.text('实拍图.png'), findsOneWidget);
      await tester.enterText(field, '查一下这里');
      await tester.pumpAndSettle();
      final viewport = tester.getRect(find.byType(CustomScrollView));
      expect(tester.getTopLeft(field).dy, greaterThanOrEqualTo(viewport.top));
      expect(
        tester.getBottomRight(send).dy,
        lessThanOrEqualTo(viewport.bottom),
      );
      expect(tester.widget<FilledButton>(send).onPressed, isNotNull);
      final pending = controller.pendingEdit = Completer<bool>();
      await tester.tap(send);
      await tester.tap(send);
      await tester.pump();
      expect(controller.edited, [('photo', '查一下这里')]);
      expect(tester.widget<FilledButton>(send).onPressed, isNull);
      pending.complete(true);
      await tester.pumpAndSettle();
      expect(find.text('实拍图.png'), findsOneWidget);
      expect(field, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a failed delivery after revert restores the composer with the original image',
    (tester) async {
      const prompt = TimelineEntry(
        id: 'retry',
        kind: TimelineKind.userMessage,
        turnId: 't1',
        text: '之前的问题',
        attachments: [
          MessageAttachment(
            name: '保留图片.png',
            remotePath: '/test/保留图片.png',
            mimeType: 'image/png',
          ),
        ],
      );
      final state = _source.copyWith(timeline: [prompt, _source.timeline[1]]);
      final controller = await _pump(tester, state);
      final pending = controller.pendingEdit = Completer<bool>();
      await tester.tap(find.byKey(const Key('edit-user-message-retry')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('edit-user-message-input-retry')),
        '修改后的问题',
      );
      await tester.tap(find.byKey(const Key('edit-user-message-send-retry')));
      await tester.pump();
      controller.show(
        state.copyWith(
          timeline: const [],
          error: '发送未获确认',
          composerDraft: '修改后的问题',
          composerClearNonce: state.composerClearNonce + 1,
          attachments: const [
            PendingAttachment(
              name: '保留图片.png',
              remotePath: '/test/保留图片.png',
              mimeType: 'image/png',
            ),
          ],
        ),
      );
      await tester.pump();
      pending.complete(true);
      await tester.pumpAndSettle();
      expect(find.text('之前的问题'), findsNothing);
      expect(find.text('第一轮结尾'), findsNothing);
      expect(find.text('修改后的问题'), findsOneWidget);
      expect(find.text('保留图片.png'), findsOneWidget);
      expect(
        find.byKey(const Key('edit-user-message-input-retry')),
        findsNothing,
      );
      expect(controller.state.error, '发送未获确认');
      expect(controller.edited, [('retry', '修改后的问题')]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'opening the keyboard keeps a scrolled history editor on screen',
    (tester) async {
      if (!onDevice) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(320, 760);
        tester.platformDispatcher.textScaleFactorTestValue = 1.5;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      }
      final prompts = List.generate(
        65,
        (i) => TimelineEntry(
          id: 'prompt-$i',
          kind: TimelineKind.userMessage,
          turnId: 't-$i',
          text: '历史消息 $i',
        ),
      );
      final controller = await _pump(
        tester,
        _source.copyWith(timeline: prompts),
      );
      final view = find.byType(CustomScrollView);
      tester.widget<CustomScrollView>(view).controller!.jumpTo(-1200);
      await tester.pumpAndSettle();
      final edit = find
          .byWidgetPredicate(
            (widget) => widget is IconButton && widget.tooltip == '编辑消息',
          )
          .hitTestable()
          .last;
      await tester.tap(edit);
      await tester.pumpAndSettle();
      if (!onDevice) {
        tester.view.viewInsets = const FakeViewPadding(bottom: 260);
        await tester.pumpAndSettle();
      }
      final viewport = tester.getRect(view);
      final field = find.byType(TextField);
      final send = find.text('发送');
      expect(tester.getTopLeft(field).dy, greaterThanOrEqualTo(viewport.top));
      expect(
        tester.getBottomRight(send).dy,
        lessThanOrEqualTo(viewport.bottom),
      );
      final original = tester.widget<TextField>(field).controller!.text;
      final id = prompts.singleWhere((e) => e.text == original).id;
      await tester.enterText(field, '修改后');
      await tester.pumpAndSettle();
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(controller.edited, [(id, '修改后')]);
      expect(find.text('修改后'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('editing cannot leak to the same item on a different server', (
    tester,
  ) async {
    const prompt = TimelineEntry(
      id: 'shared',
      kind: TimelineKind.userMessage,
      turnId: 't1',
      text: '同一份记录',
    );
    final state = _source.copyWith(timeline: [prompt, _source.timeline[1]]);
    final controller = await _pump(tester, state);
    final edit = find.byKey(const Key('edit-user-message-shared'));
    final field = find.byKey(const Key('edit-user-message-input-shared'));
    await tester.tap(edit);
    await tester.pumpAndSettle();
    await tester.enterText(field, '不应切过去');
    controller.show(state.copyWith(selectedProfileId: 'another-server'));
    await tester.pumpAndSettle();
    expect(field, findsNothing);
    await tester.tap(edit);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, prompt.text);
    expect(controller.edited, isEmpty);
  });

  testWidgets('fork action appears below each completed turn, not each item', (
    tester,
  ) async {
    final controller = await _pump(tester, _source);
    final action = find.byKey(const ValueKey('fork-turn-t1'));
    final copy = find.byKey(const ValueKey('copy-turn-t1'));
    expect(action, findsOneWidget);
    expect(find.byTooltip('从此处分叉'), findsNWidgets(2));
    expect(
      tester.getTopLeft(action).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(find.text('第一轮结尾')).dy),
    );
    expect(
      tester.getTopLeft(copy).dx,
      closeTo(tester.getRect(find.byType(CustomScrollView)).left + 9, 1),
    );
    expect(
      tester.getTopRight(copy).dx,
      closeTo(tester.getTopLeft(action).dx, 0.1),
    );
    expect(tester.getCenter(copy).dy, tester.getCenter(action).dy);
    expect(tester.getSize(copy), const Size.square(28));
    expect(tester.getSize(action), const Size.square(28));
    Rect iconRect(Finder button) => tester.getRect(
      find.descendant(
        of: button,
        matching: find.byWidget(tester.widget<IconButton>(button).icon),
      ),
    );
    final copyIcon = iconRect(copy);
    final forkIcon = iconRect(action);
    expect(copyIcon.size, const Size.square(14));
    expect(forkIcon.size, const Size.square(14));
    expect(copyIcon.top, closeTo(forkIcon.top, 0.1));
    expect(
      copyIcon.top - tester.getBottomLeft(find.text('第一轮结尾')).dy,
      inInclusiveRange(0, 7),
    );
    expect(
      tester.getTopLeft(find.text('第二轮结尾')).dy - tester.getBottomLeft(copy).dy,
      closeTo(2, 0.1),
    );

    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(find.text('从此处分叉？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(controller.forked, isEmpty);
    await tester.tap(action);
    await tester.pumpAndSettle();
    await tester.tap(find.text('创建分支'));
    await tester.pumpAndSettle();
    expect(controller.forked, ['t1']);

    controller.show(_source.copyWith(running: true, activeTurnId: 't6'));
    await tester.pump();
    expect(tester.widget<IconButton>(action).onPressed, isNull);
    controller.show(_source.copyWith(activeAgent: AgentKind.openCode));
    await tester.pumpAndSettle();
    expect(find.byTooltip('从此处分叉'), findsNothing);
    expect(find.byTooltip('复制本轮回复'), findsNothing);
  });

  testWidgets(
    'old fork confirmation cannot apply to a different thread sharing history',
    (tester) async {
      final controller = await _pump(tester, _source);
      await tester.tap(find.byKey(const ValueKey('fork-turn-t1')));
      await tester.pumpAndSettle();
      controller.show(
        _source.copyWith(activeThread: _thread.copyWith(id: 'another-fork')),
      );
      await tester.pumpAndSettle();
      expect(find.text('创建分支'), findsNothing);
      expect(controller.forked, isEmpty);
    },
  );

  testWidgets(
    'long outgoing previews share the previous turn action row on narrow screens',
    (tester) async {
      if (!onDevice) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(320, 900);
        tester.platformDispatcher.textScaleFactorTestValue = 1.5;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      }
      await _pump(
        tester,
        _source.copyWith(
          timeline: [
            _source.timeline[1],
            TimelineEntry(
              id: 'long',
              kind: TimelineKind.userMessage,
              turnId: 't2',
              detailsItemId: 'deferred',
              text: '较长的用户消息会换行。' * 6,
            ),
          ],
        ),
      );
      final rect = tester.getRect(
        find.byKey(const Key('user-message-card-long')),
      );
      final action = tester.getRect(find.byKey(const ValueKey('fork-turn-t1')));
      final copy = tester.getRect(find.byKey(const ValueKey('copy-turn-t1')));
      final viewport = tester.getRect(find.byType(CustomScrollView));
      expect(rect.right, closeTo(viewport.right - 9, 1));
      expect(rect.top, closeTo(action.top, 0.1));
      expect(copy.right, closeTo(action.left, 0.1));
      expect(rect.left, greaterThan(action.right));
      if (!onDevice) expect(rect.width, greaterThan(viewport.width * 0.70));
      expect(find.text('读取完整内容'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'actions move alongside the next prompt but never past a notice',
    (tester) async {
      _stubClipboardUnlessOnDevice(tester, onDevice);
      final previous = _source.timeline[1];
      const prompt = TimelineEntry(
        id: 'follow-up',
        kind: TimelineKind.userMessage,
        turnId: 't2',
        text: '你截图看一下',
      );
      final copy = find.byKey(const ValueKey('copy-turn-t1'));
      final fork = find.byKey(const ValueKey('fork-turn-t1'));
      final bubble = find.byKey(const Key('user-message-card-follow-up'));
      final controller = await _pump(
        tester,
        _source.copyWith(timeline: [previous]),
      );
      expect(copy, findsOneWidget);
      controller.show(
        _source.copyWith(timeline: [previous, prompt, _source.timeline[2]]),
      );
      await tester.pumpAndSettle();
      expect(copy, findsOneWidget);
      expect(fork, findsOneWidget);
      expect(
        tester.getTopLeft(bubble).dy,
        closeTo(tester.getTopLeft(copy).dy, 0.1),
      );
      expect(
        tester.getTopRight(fork).dx,
        lessThan(tester.getTopLeft(bubble).dx),
      );
      await tester.tap(copy);
      await tester.pumpAndSettle();
      expect(
        (await Clipboard.getData(Clipboard.kTextPlain))?.text,
        previous.text,
      );
      await tester.tap(fork);
      await tester.pumpAndSettle();
      await tester.tap(find.text('创建分支'));
      await tester.pumpAndSettle();
      expect(controller.forked, ['t1']);

      const notice = TimelineEntry(
        id: 'notice',
        kind: TimelineKind.notice,
        text: '状态提示',
      );
      controller.show(
        _source.copyWith(
          timeline: [previous, notice, prompt, _source.timeline[2]],
        ),
      );
      await tester.pumpAndSettle();
      expect(copy, findsOneWidget);
      expect(
        tester.getBottomLeft(fork).dy,
        lessThanOrEqualTo(tester.getTopLeft(find.text('状态提示')).dy),
      );
      expect(
        tester.getBottomLeft(find.text('状态提示')).dy,
        lessThan(tester.getTopLeft(bubble).dy),
      );
    },
  );

  testWidgets('copies raw Markdown only from the chosen completed final answer', (
    tester,
  ) async {
    _stubClipboardUnlessOnDevice(tester, onDevice);
    const markdown =
        '  # 标题\n\n```dart\n    print(1);\n```\n\n[原始链接](https://example.org)  \n';
    final first = _source.timeline[1];
    final controller = await _pump(
      tester,
      _source.copyWith(
        timeline: [
          first.copyWith(
            id: 'analysis',
            agentMessagePhase: 'commentary',
            text: '进度说明',
          ),
          first.copyWith(agentMessagePhase: 'final_answer', text: markdown),
          _source.timeline[2],
        ],
      ),
    );
    final copy = find.byKey(const ValueKey('copy-turn-t1'));
    await tester.ensureVisible(copy);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect((await Clipboard.getData(Clipboard.kTextPlain))?.text, markdown);
    expect(find.text('已复制本轮回复'), findsOneWidget);

    controller.show(
      _source.copyWith(
        timeline: [
          first.copyWith(agentMessagePhase: 'commentary'),
          _source.timeline[2].copyWith(
            agentMessagePhase: 'final_answer',
            status: 'codex.remote.displayRestricted',
            text: '',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(copy).onPressed, isNull);
    // A restricted answer may have no visible row at all. If it has one,
    // never offer to export the restricted message.
    final restricted = find.byKey(const ValueKey('copy-turn-t2'));
    expect(
      tester
          .widgetList<IconButton>(restricted)
          .every((button) => button.onPressed == null),
      isTrue,
    );
  });

  testWidgets(
    'a late history detail cannot write into the clipboard after navigation',
    (tester) async {
      _stubClipboardUnlessOnDevice(tester, onDevice);
      await Clipboard.setData(const ClipboardData(text: '保留原剪贴板'));
      final controller = await _pump(tester, _source);
      final pending = controller.pendingCopy = Completer<String?>();
      await tester.tap(find.byKey(const ValueKey('copy-turn-t1')));
      await tester.pump();
      controller.show(
        _source.copyWith(activeThread: _thread.copyWith(id: 'branch')),
      );
      await tester.pump();
      // Even returning to the original thread must not revive the stale request.
      controller.show(_source);
      await tester.pump();
      pending.complete('来自旧请求的内容');
      await tester.pumpAndSettle();
      expect((await Clipboard.getData(Clipboard.kTextPlain))?.text, '保留原剪贴板');
      expect(find.text('已复制本轮回复'), findsNothing);
    },
  );
}

void _stubClipboardUnlessOnDevice(WidgetTester tester, bool onDevice) {
  if (onDevice) return;
  String? value;
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        value = (call.arguments as Map)['text'] as String;
      }
      if (call.method == 'Clipboard.getData') return {'text': value};
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
}
