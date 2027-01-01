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
  void show(AppUiState value) => state = value;

  @override
  bool get canRepairActiveThread => !state.running && !state.submitting;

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
    expect(find.text('修复对话？'), findsOneWidget);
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
    await tester.tap(_shortcut);
    await tester.pumpAndSettle();
    expect(find.textContaining('6 万字符'), findsOneWidget);
    expect(find.textContaining('不会自动发送'), findsOneWidget);
    expect(controller.repairs, isEmpty);
    await tester.tap(find.text('确认修复'));
    await tester.pumpAndSettle();
    expect(controller.repairs, ['source']);
    expect(tester.takeException(), isNull);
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

  testWidgets('changing conversations invalidates a pending confirmation', (
    tester,
  ) async {
    final controller = await _pump(tester, _failed);
    await tester.tap(_shortcut);
    await tester.pumpAndSettle();
    controller.show(
      _failed.copyWith(
        activeThread: const AgentThread(id: 'second', title: '新对话'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('确认修复'), findsNothing);
    expect(controller.repairs, isEmpty);
  });
}
