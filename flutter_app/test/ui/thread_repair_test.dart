import 'dart:async';

import 'package:codex_remote/src/agent/codex_turn_notice.dart';
import 'package:codex_remote/src/app/app_controller.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/persistence/profile_store.dart';
import 'package:codex_remote/src/ssh/server_connection_manager.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:codex_remote/src/ui/work_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Store implements ProfileStore {
  @override
  Future<StoredProfiles> load() async => const StoredProfiles();
  @override
  Future<void> save(StoredProfiles profiles) async {}
}

class _Controller extends AppController {
  _Controller(ServerConnectionManager hosts) : super(_Store(), hosts);

  final repairs = <String>[];
  String? blocked;
  String? unsupported;
  Completer<String?>? pending;
  void show(AppUiState value) => state = value;

  @override
  bool get canRepairActiveThread => !state.running && !state.submitting;

  @override
  String? get originalRepairBlockReason => blocked;

  @override
  String? get historyRepairBlockReason => blocked ?? unsupported;

  @override
  Future<String?> reconnectActiveThread() async {
    repairs.add('connect');
    return pending?.future ?? Future.value('已重新连接');
  }

  @override
  Future<String?> rebuildActiveThread({bool restore = false}) async {
    repairs.add(restore ? 'restore' : 'rebuild');
    return restore ? '备份已恢复' : '原地修复完成';
  }

  @override
  Future<void> repairActiveThread() async =>
      repairs.add(state.activeThread!.id);
}

const _source = AppUiState(
  screen: AppScreen.work,
  activeAgentCapabilities: AgentCapabilities.codex,
  selectedProfileId: 'profile',
  activeThread: AgentThread(id: 'source', title: '旧对话', cwd: '/workspace'),
);
const _missing = 'HTTP 502 · 上游找不到之前的响应（previous_response_not_found）';
final _failed = _source.copyWith(
  timeline: [codexTurnNotice('t', _missing, retry: false)],
);
final _menu = find.byKey(const Key('work-action-menu'));
final _shortcut = find.byKey(const Key('repair-conversation-shortcut'));

Future<_Controller> _pump(WidgetTester tester, AppUiState state) async {
  final hosts = ServerConnectionManager();
  addTearDown(hosts.close);
  final controller = _Controller(hosts);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [appControllerProvider.overrideWith((_) => controller)],
      child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
    ),
  );
  await tester.pump();
  controller.show(state);
  await tester.pumpAndSettle();
  return controller;
}

Future<void> _choose(WidgetTester tester, String option) async {
  await tester.tap(_shortcut);
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.text(option));
  await tester.pumpAndSettle();
  await tester.tap(find.text(option));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('generic gateway errors keep only the manual repair action', (
    tester,
  ) async {
    final controller = await _pump(tester, _source);
    for (final error in ['HTTP 409', 'HTTP 502 · 网关错误']) {
      controller.show(
        _source.copyWith(timeline: [codexTurnNotice('t', error, retry: false)]),
      );
      await tester.pumpAndSettle();
      expect(_shortcut, findsNothing);
    }
    await tester.tap(_menu);
    await tester.pump();
    await tester.tap(find.text('修复对话'));
    await tester.pumpAndSettle();
    for (final text in ['重新连接', '原地修复', '新建对话恢复', '恢复上次备份']) {
      expect(find.text(text), findsOneWidget);
    }
    expect(controller.repairs, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(controller.repairs, isEmpty);
  });

  testWidgets('the missing response shortcut confirms once on narrow screens', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 480);
    addTearDown(tester.view.reset);
    final controller = await _pump(tester, _failed);
    expect(
      tester.getTopLeft(_shortcut).dy,
      greaterThanOrEqualTo(tester.getBottomLeft(find.text(_missing)).dy),
    );
    await _choose(tester, '新建对话恢复');
    expect(find.textContaining('6 万字符'), findsOneWidget);
    expect(find.textContaining('不会自动发送'), findsOneWidget);
    expect(controller.repairs, isEmpty);
    await tester.tap(find.text('确认修复'));
    await tester.pumpAndSettle();
    expect(controller.repairs, ['source']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reconnect only restarts the current connection', (tester) async {
    final controller = await _pump(tester, _failed);
    await _choose(tester, '重新连接');
    expect(controller.repairs, ['connect']);
    expect(find.text('已重新连接'), findsOneWidget);
    expect(find.text(_missing), findsOneWidget);
  });

  for (final (option, confirm, action, notice) in [
    ('原地修复', '确认原地修复', 'rebuild', '原地修复完成'),
    ('恢复上次备份', '确认恢复', 'restore', '备份已恢复'),
  ]) {
    testWidgets('$option requires a separate confirmation on narrow screens', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 480);
      addTearDown(tester.view.reset);
      final controller = await _pump(tester, _failed);
      await _choose(tester, option);
      expect(find.textContaining('不会自动重发消息'), findsOneWidget);
      expect(find.textContaining('新增历史'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(controller.repairs, isEmpty);
      await _choose(tester, option);
      await tester.tap(find.text(confirm));
      await tester.pumpAndSettle();
      expect(controller.repairs, [action]);
      expect(find.text(notice), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('unavailable actions show the reason and leave migration open', (
    tester,
  ) async {
    final controller = await _pump(tester, _failed);
    controller.unsupported = '仅支持 Linux 服务器';
    await tester.tap(_shortcut);
    await tester.pumpAndSettle();
    bool enabled(String title) =>
        tester.widget<ListTile>(find.widgetWithText(ListTile, title)).enabled;
    expect(find.text(controller.unsupported!), findsOneWidget);
    expect(enabled('重新连接'), isTrue);
    expect(enabled('原地修复'), isFalse);
    expect(enabled('新建对话恢复'), isTrue);
    controller.blocked = '其他 Codex 任务仍在运行';
    controller.show(_failed.copyWith(error: '更新'));
    await tester.pumpAndSettle();
    expect(find.text(controller.blocked!), findsOneWidget);
    expect(enabled('重新连接'), isFalse);
    expect(enabled('原地修复'), isFalse);
    expect(enabled('新建对话恢复'), isTrue);
    await tester.ensureVisible(find.text('恢复上次备份'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复上次备份'));
    await tester.pumpAndSettle();
    expect(find.text('确认恢复'), findsNothing);
    expect(controller.repairs, isEmpty);
  });

  testWidgets('a task starting during confirmation blocks file changes', (
    tester,
  ) async {
    final controller = await _pump(tester, _failed);
    await _choose(tester, '原地修复');
    controller.blocked = '其他 Codex 任务仍在运行';
    await tester.tap(find.text('确认原地修复'));
    await tester.pumpAndSettle();
    expect(find.text(controller.blocked!), findsOneWidget);
    expect(controller.repairs, isEmpty);
  });

  testWidgets('pending reconnect cannot be repeated or notify a new thread', (
    tester,
  ) async {
    final controller = await _pump(tester, _failed);
    controller.pending = Completer<String?>();
    await _choose(tester, '重新连接');
    await tester.tap(_shortcut);
    await tester.pumpAndSettle();
    expect(find.text('选择修复方式'), findsNothing);
    controller.show(
      _failed.copyWith(
        activeThread: const AgentThread(id: 'second', title: '新对话'),
      ),
    );
    controller.pending!.complete('已重新连接');
    await tester.pumpAndSettle();
    expect(find.text('已重新连接'), findsNothing);
    expect(controller.repairs, ['connect']);
  });

  testWidgets(
    'historical errors, ordinary prose and transient retries do not suggest repair',
    (tester) async {
      final controller = await _pump(tester, _failed);
      for (final row in [
        codexTurnNotice('next', 'HTTP 502', retry: false),
        codexTurnNotice('next', _missing, retry: true),
        const TimelineEntry(
          id: 'a',
          kind: TimelineKind.agentMessage,
          text: _missing,
        ),
      ]) {
        controller.show(_failed.copyWith(timeline: [..._failed.timeline, row]));
        await tester.pumpAndSettle();
        expect(_shortcut, findsNothing);
      }
    },
  );

  testWidgets(
    'repair is unavailable during a turn and hidden outside writable Codex work',
    (tester) async {
      final controller = await _pump(tester, _failed);
      for (final state in [
        _failed.copyWith(activeAgent: AgentKind.openCode),
        _failed.copyWith(screen: AppScreen.agentWork),
        _failed.copyWith(
          activeThread: _failed.activeThread!.copyWith(isExternallyOwned: true),
        ),
      ]) {
        controller.show(state);
        await tester.pumpAndSettle();
        await tester.tap(find.byIcon(Icons.more_vert).first);
        await tester.pump();
        expect(find.text('修复对话'), findsNothing);
        await tester.tapAt(const Offset(8, 8));
        await tester.pumpAndSettle();
      }
      controller.show(_failed.copyWith(running: true));
      await tester.pump();
      await tester.tap(_menu);
      await tester.pump();
      final option = find.ancestor(
        of: find.text('修复对话'),
        matching: find.byType(PopupMenuItem<String>),
      );
      expect(tester.widget<PopupMenuItem<String>>(option).enabled, isFalse);
      expect(_shortcut, findsNothing);
    },
  );

  for (final (option, prompt) in [
    (null, '选择修复方式'),
    ('原地修复', '确认原地修复'),
    ('新建对话恢复', '确认修复'),
    ('恢复上次备份', '确认恢复'),
  ]) {
    testWidgets('changing conversations dismisses $prompt', (tester) async {
      final controller = await _pump(tester, _failed);
      if (option == null) {
        await tester.tap(_shortcut);
        await tester.pumpAndSettle();
      } else {
        await _choose(tester, option);
      }
      expect(find.text(prompt), findsOneWidget);
      controller.show(
        _failed.copyWith(
          activeThread: const AgentThread(id: 'second', title: '新对话'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(prompt), findsNothing);
      expect(controller.repairs, isEmpty);
    });
  }
}
