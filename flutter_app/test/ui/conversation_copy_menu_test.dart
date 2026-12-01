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

class _Controller extends AppController {
  _Controller(ServerConnectionManager manager) : super(_Store(), manager);

  final export = Completer<String>();
  int requests = 0;
  void show(AppUiState value) => state = value;
  @override
  Future<String> exportActiveThreadMarkdown() {
    requests++;
    return export.future;
  }
}

const source = AppUiState(
  screen: AppScreen.work,
  activeAgentCapabilities: AgentCapabilities.codex,
  selectedProfileId: 'profile-1',
  activeThread: AgentThread(id: 'thread-2', title: '复制功能', cwd: '/work/sample'),
);

Future<_Controller> _pumpWork(WidgetTester tester, AppUiState state) async {
  final manager = ServerConnectionManager();
  addTearDown(manager.close);
  final controller = _Controller(manager);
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

List<String> trackCopies(WidgetTester tester) {
  final writes = <String>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      writes.add((call.arguments as Map)['text'] as String);
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return writes;
}

Future<void> openCopy(WidgetTester tester, {bool readOnly = false}) async {
  await tester.tap(
    find.byKey(Key(readOnly ? 'work-readonly-copy-menu' : 'work-action-menu')),
  );
  await tester.pump();
  if (readOnly) {
    expect(find.text('重命名'), findsNothing);
    expect(find.text('归档'), findsNothing);
  }
  await tester.tap(find.text('复制'));
  await tester.pump();
}

void main() {
  testWidgets('copy submenu writes the scoped link without reading history', (
    tester,
  ) async {
    final writes = trackCopies(tester);
    final controller = await _pumpWork(tester, source);
    await openCopy(tester);
    expect(find.text('复制为 Markdown'), findsOneWidget);
    await tester.tap(find.text('复制深度链接'));
    await tester.pumpAndSettle();
    expect(writes, ['asdb-agent://conversation/profile-1/codex/thread-2']);
    expect(controller.requests, 0);
    expect(find.text('已复制深度链接'), findsOneWidget);
  });

  testWidgets(
    'read-only conversation allows copying markdown without exposing mutations',
    (tester) async {
      final writes = trackCopies(tester);
      const markdown = '# 对话\n\n## AI\n\n```c\n  int i;\n```\n';
      final controller = await _pumpWork(
        tester,
        source.copyWith(screen: AppScreen.agentWork),
      );
      controller.export.complete(markdown);
      await openCopy(tester, readOnly: true);
      await tester.tap(find.text('复制为 Markdown'));
      await tester.pumpAndSettle();
      expect(writes, [markdown]);
      expect(find.text('已复制对话 Markdown'), findsOneWidget);
    },
  );

  testWidgets(
    'pending export cannot duplicate requests or replace clipboard after navigation',
    (tester) async {
      final writes = trackCopies(tester);
      final controller = await _pumpWork(tester, source);
      await openCopy(tester);
      await tester.tap(find.text('复制为 Markdown'));
      await tester.pump();
      await openCopy(tester);
      final markdownItem = find.ancestor(
        of: find.text('复制为 Markdown'),
        matching: find.byType(PopupMenuItem<String>),
      );
      expect(
        tester.widget<PopupMenuItem<String>>(markdownItem).enabled,
        isFalse,
      );
      expect(controller.requests, 1);
      controller.show(
        source.copyWith(activeThread: const AgentThread(id: 'other')),
      );
      await tester.pump();
      await tester.pump();
      controller.show(source);
      await tester.pump();
      controller.export.complete('过期内容');
      await tester.pumpAndSettle();
      expect(writes, isEmpty);
      expect(find.text('已复制对话 Markdown'), findsNothing);
    },
  );

  testWidgets('incomplete history reports failure without updating clipboard', (
    tester,
  ) async {
    final writes = trackCopies(tester);
    final controller = await _pumpWork(tester, source);
    await openCopy(tester);
    await tester.tap(find.text('复制为 Markdown'));
    await tester.pump();
    controller.export.completeError(StateError('未取得完整历史'));
    await tester.pumpAndSettle();
    expect(writes, isEmpty);
    expect(find.text('未取得完整历史'), findsOneWidget);
  });
}
