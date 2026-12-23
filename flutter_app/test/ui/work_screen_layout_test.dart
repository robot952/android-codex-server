import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:codex_remote/src/agent/codex_model_catalog.dart';
import 'package:codex_remote/src/app/app_controller.dart';
import 'package:codex_remote/src/app/request_usage_controller.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/persistence/profile_store.dart';
import 'package:codex_remote/src/platform/local_file_exporter.dart';
import 'package:codex_remote/src/ssh/server_connection_manager.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:codex_remote/src/ui/work_screen.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';

import '../support/request_usage_fixture.dart';

class _MemoryStore implements ProfileStore {
  @override
  Future<StoredProfiles> load() async => const StoredProfiles();

  @override
  Future<void> save(StoredProfiles value) async {}
}

class _LayoutController extends AppController {
  // The production constructor uses private positional fields, so a public
  // super-parameter cannot be used from this test library.
  // ignore: use_super_parameters
  _LayoutController(ProfileStore store, ServerConnectionManager manager)
    : super(store, manager);

  void showState(AppUiState value) => state = value;
}

class _PaginationController extends _LayoutController {
  _PaginationController(super.store, super.manager);

  Future<void> Function()? onLoadOlder;
  int loadOlderCalls = 0;

  @override
  Future<void> loadOlderTurns() async {
    loadOlderCalls += 1;
    await onLoadOlder?.call();
  }
}

class _TrackingFileExporter implements LocalFileExporter {
  int beginCalls = 0;

  @override
  Future<LocalFileExportSession?> begin({
    required String fileName,
    String mimeType = 'application/octet-stream',
  }) async {
    beginCalls += 1;
    return null;
  }
}

class _RecordingImagePicker extends ImagePicker {
  double? galleryMaxWidth;
  double? galleryMaxHeight;
  int? galleryQuality;
  int? galleryLimit;
  bool? galleryMetadata;
  ImageSource? cameraSource;
  double? cameraMaxWidth;
  double? cameraMaxHeight;
  int? cameraQuality;
  bool? cameraMetadata;

  @override
  Future<List<XFile>> pickMultiImage({
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    int? limit,
    bool requestFullMetadata = true,
  }) async {
    galleryMaxWidth = maxWidth;
    galleryMaxHeight = maxHeight;
    galleryQuality = imageQuality;
    galleryLimit = limit;
    galleryMetadata = requestFullMetadata;
    return const <XFile>[];
  }

  @override
  Future<XFile?> pickImage({
    required ImageSource source,
    double? maxWidth,
    double? maxHeight,
    int? imageQuality,
    CameraDevice preferredCameraDevice = CameraDevice.rear,
    bool requestFullMetadata = true,
  }) async {
    cameraSource = source;
    cameraMaxWidth = maxWidth;
    cameraMaxHeight = maxHeight;
    cameraQuality = imageQuality;
    cameraMetadata = requestFullMetadata;
    return null;
  }
}

TapGestureRecognizer _linkRecognizer(WidgetTester tester, String text) {
  final recognizer = _maybeLinkRecognizer(tester, text);
  if (recognizer != null) return recognizer;
  throw TestFailure('No clickable link span found for $text');
}

TapGestureRecognizer? _maybeLinkRecognizer(WidgetTester tester, String text) {
  for (final selectable in tester.widgetList<SelectableText>(
    find.byType(SelectableText),
  )) {
    final recognizer = _findLinkRecognizer(selectable.textSpan, text);
    if (recognizer != null) return recognizer;
  }
  for (final richText in tester.widgetList<Text>(find.byType(Text))) {
    final recognizer = _findLinkRecognizer(richText.textSpan, text);
    if (recognizer != null) return recognizer;
  }
  for (final richText in tester.widgetList<RichText>(find.byType(RichText))) {
    final recognizer = _findLinkRecognizer(richText.text, text);
    if (recognizer != null) return recognizer;
  }
  return null;
}

TapGestureRecognizer? _findLinkRecognizer(InlineSpan? span, String text) {
  if (span is! TextSpan) return null;
  if ((span.text ?? '').contains(text) &&
      span.recognizer is TapGestureRecognizer) {
    return span.recognizer! as TapGestureRecognizer;
  }
  for (final child in span.children ?? const <InlineSpan>[]) {
    final recognizer = _findLinkRecognizer(child, text);
    if (recognizer != null) return recognizer;
  }
  return null;
}

RichText _richTextContaining(WidgetTester tester, String text) {
  return tester
      .widgetList<RichText>(find.byType(RichText))
      .firstWhere((widget) => widget.text.toPlainText().contains(text));
}

double _contrastRatio(Color first, Color second) {
  final brighter = math.max(
    first.computeLuminance(),
    second.computeLuminance(),
  );
  final darker = math.min(first.computeLuminance(), second.computeLuminance());
  return (brighter + 0.05) / (darker + 0.05);
}

Finder _popupItemForText(String text) => find.ancestor(
  of: find.text(text),
  matching: find.byWidgetPredicate((widget) => widget is PopupMenuItem),
);

Future<void> _jumpToTranscriptStart(
  WidgetTester tester,
  ScrollController controller,
) async {
  for (var attempt = 0; attempt < 8; attempt += 1) {
    controller.jumpTo(controller.position.minScrollExtent);
    await tester.pumpAndSettle();
    if ((controller.position.pixels - controller.position.minScrollExtent)
            .abs() <
        0.5) {
      return;
    }
  }
  throw TestFailure('Transcript did not settle at its minimum scroll extent');
}

// Initial scroll anchoring may consume several frames. A live shimmer never
// settles, so wait for the actual header to accept a tap instead.
Future<void> _tapLiveHeader(WidgetTester tester, Finder header) async {
  for (
    var frame = 0;
    frame < 20 && header.hitTestable().evaluate().isEmpty;
    frame++
  ) {
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(header.hitTestable(), findsOneWidget);
  await tester.tap(header.hitTestable());
}

Future<void> verifyCodexModelPicker(WidgetTester tester) async {
  final manager = ServerConnectionManager();
  final controller = _LayoutController(_MemoryStore(), manager);
  addTearDown(manager.close);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [appControllerProvider.overrideWith((ref) => controller)],
      child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
    ),
  );
  await tester.pump(const Duration(milliseconds: 100));
  const key = AgentConnectionKey(profileId: 'server', agent: AgentKind.codex);
  final native = nativeCodexModels(const [
    AgentModel(
      id: 'gpt-6.3-astra',
      description: 'OpenAI GPT routed through Sub2API.',
    ),
    AgentModel(
      id: 'fixture-extra',
      description: 'Custom model routed through Sub2API.',
    ),
  ], const {});
  controller.showState(
    AppUiState(
      screen: AppScreen.work,
      profiles: const [ServerProfile(id: 'server')],
      selectedProfileId: 'server',
      activeThread: const AgentThread(id: 't', title: '档位'),
      activeAgentCapabilities: AgentCapabilities.codex,
      models: native,
      agentModelLists: {key: native},
      selectedModel: 'gpt-6.3-astra',
      selectedEffort: 'low',
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('composer-model-button')));
  await tester.pumpAndSettle();
  expect(find.text('GPT-6.3-Astra'), findsOneWidget);
  expect(find.textContaining('Sub2API'), findsNothing);
  expect(find.text('fixture-extra'), findsNothing);
  for (final effort in ['低', '中', '高', '极高', '最高', 'Ultra']) {
    expect(find.text(effort), findsWidgets);
  }
  expect(find.byKey(const ValueKey('persistent-mode-toggle')), findsOneWidget);
  await tester.tap(find.text('Ultra'));
  await tester.pumpAndSettle();
  expect(controller.state.selectedEffort, 'ultra');
  await tester.tap(find.byKey(const ValueKey('manage-models')));
  await tester.pumpAndSettle();
  expect(find.text('Codex 内置模型'), findsOneWidget);
  expect(find.text('fixture-extra'), findsNothing);
  await tester.tap(find.byKey(const ValueKey('add-custom-model')));
  await tester.pumpAndSettle();
  await tester.enterText(
    find.byKey(const ValueKey('custom-model-id')),
    'fixture-extra',
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('save-custom-model')));
  await tester.pumpAndSettle();
  final models = controller.state.models;
  expect(models.map((model) => model.id), ['gpt-6.3-astra', 'fixture-extra']);
  expect(models.first.isCustom, isFalse);
  expect(models.last.isCustom, isTrue);
  expect(controller.state.selectedEffort, 'ultra');
  expect(tester.takeException(), isNull);
}

void main() {
  testWidgets(
    'Codex shows native efforts and only saved extras',
    verifyCodexModelPicker,
  );
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'footer changes reuse row keys and rebase reversed child indices',
    (tester) async {
      final manager = ServerConnectionManager();
      final controller = _LayoutController(_MemoryStore(), manager);
      addTearDown(manager.close);
      const row = TimelineEntry(
        id: 'dup',
        kind: TimelineKind.agentMessage,
        text: '正文',
      );
      const original = AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'thread', title: '对话'),
        timeline: [row, row],
      );
      controller.showState(original);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((ref) => controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Key rowKey(int n) {
        final key = ValueKey(
          '${original.activeThread!.id}:entry::TimelineKind.agentMessage:dup:$n',
        );
        return tester.widget<Padding>(find.byKey(key)).key!;
      }

      int? indexOf(Key key) => tester
          .widgetList<SliverList>(find.bySubtype<SliverList>())
          .map((sliver) => sliver.delegate)
          .whereType<SliverChildBuilderDelegate>()
          .firstWhere(
            (delegate) => delegate.findChildIndexCallback?.call(key) != null,
          )
          .findChildIndexCallback!(key);
      final first = rowKey(0);
      final second = rowKey(1);
      expect(indexOf(second), indexOf(first)! - 1);
      final before = indexOf(first)!;
      controller.showState(
        original.copyWith(aggregateDiff: 'diff --git a/a b/a'),
      );
      await tester.pumpAndSettle();
      expect(rowKey(0), same(first));
      expect(rowKey(1), same(second));
      expect(indexOf(first), before + 1);
      expect(indexOf(const ValueKey('aggregate-diff')), 1);
      expect(indexOf(const ValueKey('transcript-tail-spacer')), 0);
    },
  );

  for (final width in [440.0, 600.0]) {
    testWidgets('processing strip is compact and right aligned at $width dp', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 800);
      addTearDown(tester.view.reset);
      final manager = ServerConnectionManager();
      final controller = _LayoutController(_MemoryStore(), manager);
      addTearDown(manager.close);
      final usage = RequestUsageController(MemoryRequestUsageStore());
      await usage.ready;
      usage.observe(
        profileId: 'server',
        agent: AgentKind.codex,
        provider: 'fixture-provider',
        threadId: 'thread',
        params: usageParams(
          input: 174600,
          output: 450,
          metrics: {'firstTokenMillis': 8150},
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appControllerProvider.overrideWith((ref) => controller),
            requestUsageProvider.overrideWith((ref) => usage),
          ],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      controller.showState(
        AppUiState(
          screen: AppScreen.work,
          selectedProfileId: 'server',
          activeThread: const AgentThread(
            id: 'thread',
            title: '布局验证',
            modelProvider: 'fixture-provider',
          ),
          running: true,
          activeTurnId: 'turn-1',
          // Picking the next effort must not relabel an accepted turn.
          selectedEffort: width == 600 ? 'low' : 'persistent',
          turnTiming: TurnTiming(
            threadId: 'thread',
            turnId: 'turn-1',
            startedAtMillis: DateTime.now().millisecondsSinceEpoch - 363000,
            effort: width == 600 ? 'persistent' : 'high',
          ),
          timeline: List.generate(
            30,
            (index) => TimelineEntry(
              id: 'reply-$index',
              kind: TimelineKind.agentMessage,
              text: '历史消息 $index：保持正常的消息间距。',
            ),
          ),
          aggregateDiff:
              'diff --git a/file b/file\n--- a/file\n+++ b/file\n@@ -1 +1 @@\n-old\n+new',
        ),
      );
      for (var frame = 0; frame < 6; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final footer = tester.getRect(
        find.byKey(const ValueKey('turn-timing-footer')).last,
      );
      final metrics = tester.getRect(
        find.byKey(const ValueKey('request-usage-summary')),
      );
      final previous = tester.getRect(
        find.byKey(const ValueKey('aggregate-diff')).last,
      );
      final composer = tester.getRect(
        find.byKey(const Key('composer-surface')),
      );
      expect(footer.height, 24);
      expect(footer.top - previous.bottom, closeTo(4, 0.1));
      expect(composer.top - footer.bottom, closeTo(7, 0.1));
      expect(
        metrics.right - tester.getRect(find.text('8.15s')).right,
        closeTo(3, 0.1),
      );
      expect(
        tester.getCenter(find.text('正在处理')).dy,
        closeTo(tester.getCenter(find.text('6m 3s')).dy, 1),
      );
      final persistentIndicator = find.byKey(
        const ValueKey('persistent-turn-indicator'),
      );
      if (width == 600) {
        expect(persistentIndicator, findsOneWidget);
        expect(tester.getSize(persistentIndicator), const Size.square(16));
        expect(
          tester.getRect(persistentIndicator).left,
          greaterThan(tester.getRect(find.text('6m 3s')).right),
        );
        expect(
          tester.getRect(persistentIndicator).right,
          lessThan(metrics.left),
        );
      } else {
        expect(persistentIndicator, findsNothing);
      }
      expect(find.text('174.6k').hitTestable(), findsOneWidget);
      expect(find.text('8.15s').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'persistent timer follows both loops and respects reduced motion',
    (tester) async {
      final manager = ServerConnectionManager();
      final controller = _LayoutController(_MemoryStore(), manager);
      addTearDown(manager.close);
      final usage = RequestUsageController(MemoryRequestUsageStore());
      await usage.ready;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appControllerProvider.overrideWith((ref) => controller),
            requestUsageProvider.overrideWith((ref) => usage),
          ],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      final now = DateTime.now().millisecondsSinceEpoch;
      final timing = TurnTiming(
        threadId: 'thread',
        turnId: 'turn',
        effort: 'persistent',
        startedAtMillis: now - 3000,
      );
      final running = AppUiState(
        screen: AppScreen.work,
        activeThread: const AgentThread(id: 'thread', title: '持续模式'),
        running: true,
        activeTurnId: 'turn',
        turnTiming: timing,
        selectedEffort: 'low',
      );
      controller.showState(running);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final marker = find.byKey(const ValueKey('persistent-turn-indicator'));
      final bounds = tester.getRect(marker);
      // Sample a full cycle without assuming where on the path it starts.
      final samples = <Offset>[];
      for (var i = 0; i < 8; i++) {
        expect(
          marker,
          paints
            ..path()
            ..something((name, args) {
              if (name != #drawCircle) return false;
              samples.add(args.first as Offset);
              return true;
            }),
        );
        expect(tester.getRect(marker), bounds);
        await tester.pump(const Duration(milliseconds: 250));
      }
      final middle = bounds.width / 2;
      expect(samples.any((p) => p.dx < middle - 3), isTrue);
      expect(samples.any((p) => p.dx > middle + 3), isTrue);
      expect(
        samples.every((p) => (Offset.zero & bounds.size).contains(p)),
        isTrue,
      );

      final dispatcher = tester.platformDispatcher;
      addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
      dispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      await tester.pump();
      expect(marker, paints..path(color: const Color(0xFFDCC3FF)));
      expect(marker, paintsExactlyCountTimes(#drawCircle, 0));
      dispatcher.clearAccessibilityFeaturesTestValue();
      await tester.pump();
      expect(marker, paints..circle());

      controller.showState(
        running.copyWith(
          running: false,
          activeTurnId: null,
          turnTiming: timing.copyWith(completedAtMillis: now),
        ),
      );
      await tester.pumpAndSettle();
      expect(marker, findsNothing);
    },
  );

  testWidgets(
    'request metrics appear only while processing without scope leaks',
    (tester) async {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(640, 1600);
      addTearDown(tester.view.reset);
      final manager = ServerConnectionManager();
      final controller = _LayoutController(_MemoryStore(), manager);
      addTearDown(manager.close);
      final store = MemoryRequestUsageStore();
      final usage = RequestUsageController(store);
      await usage.ready;
      usage.observe(
        profileId: 'server',
        agent: AgentKind.codex,
        provider: 'fixture-provider',
        threadId: 'thread',
        params: usageParams(
          requestId: 'turn-old-request',
          turnId: 'turn-old',
          input: 12345,
          metrics: {'firstTokenMillis': 350},
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appControllerProvider.overrideWith((ref) => controller),
            requestUsageProvider.overrideWith((ref) => usage),
          ],
          child: MaterialApp(
            theme: buildCodexTheme(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(2)),
              child: child!,
            ),
            home: const WorkScreen(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      final now = DateTime.now().millisecondsSinceEpoch;
      final running = AppUiState(
        screen: AppScreen.work,
        selectedProfileId: 'server',
        activeThread: const AgentThread(
          id: 'thread',
          title: '统计布局',
          modelProvider: 'fixture-provider',
        ),
        running: true,
        activeTurnId: 'turn-1',
        turnTiming: TurnTiming(
          threadId: 'thread',
          startedAtMillis: now - 363000,
        ),
      );
      controller.showState(running);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      final summary = find.byKey(const ValueKey('request-usage-summary'));
      expect(summary, findsOneWidget);
      expect(
        find.descendant(of: summary, matching: find.text('12.3k')),
        findsNothing,
      );
      expect(
        find.descendant(of: summary, matching: find.text('—')),
        findsNWidgets(4),
      );
      expect(tester.getSize(summary).height, inInclusiveRange(24, 40));
      // Even at 320 dp and 2x text the elapsed time stays beside the label.
      expect(
        tester.getCenter(find.text('正在处理')).dy,
        closeTo(tester.getCenter(find.text('6m 3s')).dy, 1),
      );
      expect(tester.takeException(), isNull);

      usage.observe(
        profileId: 'server',
        agent: AgentKind.codex,
        provider: 'fixture-provider',
        threadId: 'thread',
        params: usageParams(
          requestId: 'turn-current-request',
          turnId: 'turn-1',
          input: 6789,
          metrics: {'firstTokenMillis': 450},
        ),
      );
      expect(
        usage.state
            .latestForTurn(
              profileId: 'server',
              agent: AgentKind.codex,
              provider: 'fixture-provider',
              threadId: 'thread',
              turnId: 'turn-1',
            )
            ?.inputTokens,
        6789,
      );
      await tester.pump();
      expect(
        find.descendant(of: summary, matching: find.text('6.7k')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: summary, matching: find.text('12.3k')),
        findsNothing,
      );

      controller.showState(running.copyWith(selectedProfileId: 'other-server'));
      await tester.pump();
      expect(
        find.descendant(of: summary, matching: find.text('12.3k')),
        findsNothing,
      );
      controller.showState(
        running.copyWith(
          running: false,
          activeTurnId: null,
          turnTiming: TurnTiming(
            threadId: 'thread',
            startedAtMillis: now - 2000,
            completedAtMillis: now,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(summary, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  test('matches the legacy follow-output state machine', () {
    expect(
      updatedFollowOutput(
        current: false,
        userDragging: false,
        canScrollForward: false,
      ),
      isTrue,
    );
    expect(
      updatedFollowOutput(
        current: true,
        userDragging: true,
        canScrollForward: true,
      ),
      isFalse,
    );
    expect(
      updatedFollowOutput(
        current: false,
        userDragging: false,
        canScrollForward: true,
      ),
      isFalse,
    );
  });

  List<TimelineEntry> entries(int start, int count) => [
    for (var index = start; index < start + count; index += 1)
      TimelineEntry(
        id: 'timeline-$index',
        kind: TimelineKind.agentMessage,
        text: '消息 $index',
      ),
  ];

  AppUiState timelineState({
    required List<TimelineEntry> timeline,
    String? olderTurnsCursor,
    bool olderTurnsLoading = false,
    bool loading = false,
  }) => AppUiState(
    screen: AppScreen.work,
    activeThread: const AgentThread(id: 'timeline-thread', title: '分页会话'),
    activeAgentCapabilities: AgentCapabilities.codex,
    timeline: timeline,
    olderTurnsCursor: olderTurnsCursor,
    olderTurnsLoading: olderTurnsLoading,
    loading: loading,
  );

  testWidgets('opens an existing conversation at the latest message', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager)
      ..showState(timelineState(timeline: const [], loading: true));
    addTearDown(() async => manager.close());

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pump();
    controller.showState(
      timelineState(timeline: entries(0, 40), loading: false),
    );
    await tester.pumpAndSettle();

    final scrollbar = tester.widget<Scrollbar>(
      find.byKey(const Key('transcript-scrollbar')),
    );
    final scrollView = tester.widget<CustomScrollView>(
      find.byType(CustomScrollView),
    );
    expect(scrollbar.controller, same(scrollView.controller));
    expect(scrollbar.thumbVisibility, isFalse);
    expect(scrollbar.trackVisibility, isFalse);
    expect(scrollbar.interactive, isTrue);
    expect(scrollbar.thickness, 4);
    expect(find.text('消息 39'), findsOneWidget);
    expect(find.text('消息 0'), findsNothing);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 160));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    final scrollbarPainter = tester
        .widgetList<CustomPaint>(
          find.descendant(
            of: find.byKey(const Key('transcript-scrollbar')),
            matching: find.byType(CustomPaint),
          ),
        )
        .map((paint) => paint.foregroundPainter)
        .whereType<ScrollbarPainter>()
        .single;
    expect(scrollbarPainter.fadeoutOpacityAnimation.value, greaterThan(0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('opens a short conversation at the top of the transcript', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager)
      ..showState(
        timelineState(
          timeline: const <TimelineEntry>[
            TimelineEntry(
              id: 'short-user',
              kind: TimelineKind.userMessage,
              text: '短对话第一条',
            ),
            TimelineEntry(
              id: 'short-agent',
              kind: TimelineKind.agentMessage,
              text: '短对话回复',
            ),
          ],
        ),
      );
    addTearDown(() async => manager.close());

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final scrollViewFinder = find.byType(CustomScrollView);
    final scrollView = tester.widget<CustomScrollView>(scrollViewFinder);
    final viewport = tester.getRect(scrollViewFinder);
    final firstMessage = tester.getRect(find.text('短对话第一条'));

    expect(firstMessage.top, lessThan(viewport.top + 80));
    expect(scrollView.controller!.position.pixels, closeTo(0, 0.01));
    expect(scrollView.controller!.position.maxScrollExtent, closeTo(0, 0.01));

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    expect(find.text('短对话回复'), findsOneWidget);

    tester.view.viewInsets = const FakeViewPadding();
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.text('短对话第一条')).top,
      closeTo(firstMessage.top, 1),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'keeps an activity-only transcript at the bottom of the viewport',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 840);
      addTearDown(tester.view.reset);

      final manager = ServerConnectionManager();
      final controller = _LayoutController(_MemoryStore(), manager)
        ..showState(
          const AppUiState(
            screen: AppScreen.work,
            activeThread: AgentThread(id: 'activity-only-thread'),
            activeAgentCapabilities: AgentCapabilities.codex,
            timeline: <TimelineEntry>[
              TimelineEntry(
                id: 'activity-only-agent',
                kind: TimelineKind.subAgent,
                status: 'completed',
                turnId: 'activity-turn',
                subAgentPath: 'team/release_url_audit',
                subAgentThreadId: 'activity-child',
                subAgentActivity: 'completed',
              ),
            ],
          ),
        );
      addTearDown(() async => manager.close());

      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((ref) => controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final viewport = tester.getRect(find.byType(CustomScrollView));
      final activity = tester.getRect(
        find.byKey(const ValueKey('sub-agent-activity:activity-only-agent:0')),
      );
      expect(activity.bottom, greaterThan(viewport.bottom - 24));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('opens a long cached conversation without chasing its extent', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final timeline = <TimelineEntry>[
      for (var index = 0; index < 253; index += 1)
        TimelineEntry(
          id: 'cached-$index',
          kind: TimelineKind.agentMessage,
          text:
              '缓存消息 $index\n'
              '${List.filled(index % 9 + 1, '不同高度的缓存内容').join('\n')}',
        ),
    ];
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager)
      ..showState(
        timelineState(
          timeline: timeline,
          olderTurnsCursor: 'older',
          loading: true,
        ),
      );
    addTearDown(() async => manager.close());

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pump();

    final scrollViewFinder = find.byType(CustomScrollView);
    final scrollView = tester.widget<CustomScrollView>(scrollViewFinder);
    final latestFinder = find.text(timeline.last.text);
    expect(scrollView.anchor, 1);
    expect(latestFinder, findsOneWidget);

    void expectStableBottom() {
      final position = scrollView.controller!.position;
      expect(position.pixels, closeTo(0, 0.01));
      expect(position.maxScrollExtent, closeTo(0, 0.01));
      expect(position.outOfRange, isFalse);
      expect(latestFinder, findsOneWidget);
    }

    expectStableBottom();
    for (var frame = 0; frame < 12; frame += 1) {
      await tester.pump(const Duration(milliseconds: 16));
      expectStableBottom();
    }

    controller.showState(controller.state.copyWith(loading: false));
    for (var frame = 0; frame < 12; frame += 1) {
      await tester.pump(const Duration(milliseconds: 16));
      expectStableBottom();
    }

    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    for (var frame = 0; frame < 14; frame += 1) {
      await tester.pump(const Duration(milliseconds: 16));
      expectStableBottom();
    }
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps reading text still on every streaming frame', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager)
      ..showState(timelineState(timeline: entries(0, 60)));
    addTearDown(() async => manager.close());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final view = find.byType(CustomScrollView);
    final position = tester.widget<CustomScrollView>(view).controller!.position;
    position.jumpTo(-180);
    await tester.pumpAndSettle();
    final reading = find.text('消息 52');
    final readingTop = tester.getTopLeft(reading).dy;
    expect(readingTop, greaterThan(tester.getTopLeft(view).dy));
    expect(readingTop, lessThan(tester.getBottomLeft(view).dy));

    for (var chunk = 1; chunk <= 8; chunk += 1) {
      controller.showState(
        controller.state.copyWith(
          running: true,
          timeline: [
            ...entries(0, 60),
            TimelineEntry(
              id: 'streaming-entry',
              kind: TimelineKind.agentMessage,
              text: List.filled(chunk, '正在逐行输出的新内容').join('\n'),
            ),
          ],
        ),
      );
      for (var frame = 0; frame < 3; frame += 1) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(
          tester.getTopLeft(reading).dy,
          closeTo(readingTop, 0.5),
          reason: 'chunk $chunk frame $frame',
        );
      }
    }
    expect(find.byTooltip('回到底部'), findsOneWidget);
    controller.showState(
      controller.state.copyWith(
        timeline: [...controller.state.timeline, ...entries(300, 80)],
      ),
    );
    for (var frame = 0; frame < 3; frame += 1) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(reading, findsOneWidget);
      expect(tester.getTopLeft(reading).dy, closeTo(readingTop, 0.5));
    }
    controller.showState(controller.state.copyWith(running: false));
    for (var frame = 0; frame < 3; frame += 1) {
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.getTopLeft(reading).dy, closeTo(readingTop, 0.5));
    }
    await tester.tap(find.byTooltip('回到底部'));
    for (var frame = 0; frame < 20; frame += 1) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(position.pixels, closeTo(0, 0.01));
    controller.showState(
      controller.state.copyWith(
        timeline: [...controller.state.timeline, ...entries(100, 5)],
      ),
    );
    await tester.pumpAndSettle();
    expect(position.pixels, closeTo(0, 0.01));
    expect(find.text('消息 104'), findsOneWidget);
    position.jumpTo(-200);
    await tester.pumpAndSettle();
    controller.showState(
      timelineState(timeline: entries(200, 50)).copyWith(
        activeThread: const AgentThread(id: 'different-thread', title: '另一个会话'),
      ),
    );
    await tester.pumpAndSettle();
    expect(position.pixels, closeTo(0, 0.01));
    expect(find.text('消息 249'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'does not re-anchor a manually positioned transcript while running',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 840);
      addTearDown(tester.view.reset);

      final manager = ServerConnectionManager();
      final controller = _LayoutController(_MemoryStore(), manager)
        ..showState(timelineState(timeline: entries(0, 60)));
      addTearDown(() async => manager.close());

      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((ref) => controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final scrollView = tester.widget<CustomScrollView>(
        find.byType(CustomScrollView),
      );
      final position = scrollView.controller!.position;
      position.jumpTo(
        (position.minScrollExtent + position.maxScrollExtent) / 2,
      );
      await tester.pump();
      final viewport = tester.getRect(find.byType(CustomScrollView));
      final reading = entries(0, 60)
          .map((entry) => find.text(entry.text))
          .firstWhere(
            (finder) =>
                finder.evaluate().isNotEmpty &&
                viewport.contains(tester.getCenter(finder)),
          );
      final before = tester.getTopLeft(reading).dy;

      controller.showState(
        controller.state.copyWith(
          running: true,
          timeline: [
            ...controller.state.timeline,
            const TimelineEntry(
              id: 'streaming-entry',
              kind: TimelineKind.agentMessage,
              text: '后台继续输出的新内容',
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.getTopLeft(reading).dy, closeTo(before, 0.5));
      expect(position.pixels, lessThan(-1));
      expect(find.byTooltip('回到底部'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('hides the English compaction guidance from the transcript', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager)
      ..showState(
        timelineState(
          timeline: const [
            TimelineEntry(
              id: 'compaction-notice',
              kind: TimelineKind.notice,
              text: '上下文已压缩',
            ),
            TimelineEntry(
              id: 'compaction-guidance',
              kind: TimelineKind.agentMessage,
              text:
                  'Head off long conversations before they cause the model to be less accurate. '
                  'Start a new thread when possible to keep threads small and targeted.',
            ),
          ],
        ),
      );
    addTearDown(() async => manager.close());

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('上下文已压缩'), findsOneWidget);
    expect(find.textContaining('model to be less accurate'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('hides provider thinking tags from assistant timeline rows', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager)
      ..showState(
        timelineState(
          timeline: const [
            TimelineEntry(
              id: 'tagged-agent',
              kind: TimelineKind.agentMessage,
              text: '<thinking>内部草稿</thinking>\n最终回复',
            ),
            TimelineEntry(
              id: 'streaming-agent',
              kind: TimelineKind.agentMessage,
              text: '<thinking>尚未闭合的内部草稿',
            ),
            TimelineEntry(
              id: 'tagged-reasoning',
              kind: TimelineKind.reasoning,
              title: '思考过程',
              text: '<thinking>检查布局</thinking>',
            ),
          ],
        ),
      );
    addTearDown(() async => manager.close());

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('最终回复'), findsOneWidget);
    expect(find.text('思考过程'), findsOneWidget);
    expect(find.textContaining('<thinking>'), findsNothing);
    expect(find.textContaining('内部草稿'), findsNothing);
    expect(find.textContaining('尚未闭合'), findsNothing);

    await tester.tap(find.text('思考过程'));
    await tester.pumpAndSettle();

    expect(find.text('检查布局'), findsOneWidget);
    expect(find.textContaining('<thinking>'), findsNothing);

    // Input/loading rebuilds may reuse parsed history, but an update to an
    // existing message must still invalidate it even when item count is stable.
    controller.showState(controller.state.copyWith(composerDraft: '草稿'));
    await tester.pumpAndSettle();
    expect(find.text('检查布局'), findsOneWidget);
    controller.showState(
      controller.state.copyWith(
        timeline: [
          for (final entry in controller.state.timeline)
            if (entry.id == 'streaming-agent')
              entry.copyWith(text: '<thinking>内部草稿</thinking>新的回复')
            else
              entry,
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('新的回复'), findsOneWidget);
    expect(find.text('检查布局'), findsOneWidget);
    expect(find.textContaining('内部草稿'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps cached history visible with a centered loading state', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async => manager.close());

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    controller.showState(
      timelineState(timeline: entries(0, 12), loading: true),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('消息 11'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsWidgets);

    controller.showState(
      timelineState(timeline: entries(0, 40), loading: false),
    );
    await tester.pumpAndSettle();

    expect(find.text('消息 39'), findsOneWidget);
    expect(find.text('消息 0'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'cancels older-page loading when the pull returns below threshold',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 840);
      addTearDown(tester.view.reset);

      final manager = ServerConnectionManager();
      final controller = _PaginationController(_MemoryStore(), manager)
        ..showState(
          timelineState(timeline: entries(0, 40), olderTurnsCursor: 'page-2'),
        );
      addTearDown(() async => manager.close());
      controller.onLoadOlder = () async {};

      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((ref) => controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final scrollViewFinder = find.byType(CustomScrollView);
      final scrollView = tester.widget<CustomScrollView>(scrollViewFinder);
      await _jumpToTranscriptStart(tester, scrollView.controller!);

      final rect = tester.getRect(scrollViewFinder);
      final gesture = await tester.startGesture(
        Offset(rect.center.dx, rect.top + 80),
      );
      await gesture.moveBy(const Offset(0, 220));
      await tester.pump();
      expect(find.text('松开加载更多'), findsOneWidget);

      await gesture.moveBy(const Offset(0, -400));
      await tester.pump();
      expect(find.text('松开加载更多'), findsNothing);

      await gesture.up();
      await tester.pumpAndSettle();
      expect(controller.loadOlderCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('shows the release label while an older-page pull is held', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _PaginationController(_MemoryStore(), manager)
      ..showState(
        timelineState(timeline: entries(0, 40), olderTurnsCursor: 'page-2'),
      );
    addTearDown(() async => manager.close());
    controller.onLoadOlder = () async {};

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final scrollViewFinder = find.byType(CustomScrollView);
    final scrollView = tester.widget<CustomScrollView>(scrollViewFinder);
    await _jumpToTranscriptStart(tester, scrollView.controller!);

    final rect = tester.getRect(scrollViewFinder);
    final gesture = await tester.startGesture(
      Offset(rect.center.dx, rect.top + 80),
    );
    await gesture.moveBy(const Offset(0, 220));
    await tester.pump();

    expect(find.text('松开加载更多'), findsOneWidget);
    expect(controller.loadOlderCalls, 0);

    await gesture.up();
    await tester.pumpAndSettle();
    expect(controller.loadOlderCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('pauses follow output when timeline text is selected', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager)
      ..showState(timelineState(timeline: entries(0, 40)));
    addTearDown(() async => manager.close());

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final scrollView = tester.widget<CustomScrollView>(
      find.byType(CustomScrollView),
    );
    await _jumpToTranscriptStart(tester, scrollView.controller!);
    expect(find.byTooltip('回到底部'), findsNothing);

    final selectionTheme = Theme.of(
      tester.element(find.text('消息 0')),
    ).textSelectionTheme;
    expect(selectionTheme.selectionColor, codexSelection);
    expect(selectionTheme.selectionHandleColor, codexAmber);

    await tester.longPress(find.text('消息 0'));
    await tester.pumpAndSettle();

    expect(find.byTooltip('回到底部'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps the selection toolbar near a middle long press', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager)
      ..showState(
        timelineState(
          timeline: <TimelineEntry>[
            TimelineEntry(
              id: 'long-selection-message',
              kind: TimelineKind.agentMessage,
              text: List.generate(
                120,
                (index) => '这是用于验证长按选择位置的长回复第 $index 行。',
              ).join('\n'),
            ),
          ],
        ),
      );
    addTearDown(() async => manager.close());

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final scrollViewFinder = find.byType(CustomScrollView);
    final scrollView = tester.widget<CustomScrollView>(scrollViewFinder);
    final position = scrollView.controller!.position;
    scrollView.controller!.jumpTo(
      (position.minScrollExtent + position.maxScrollExtent) / 2,
    );
    await tester.pumpAndSettle();

    final viewport = tester.getRect(scrollViewFinder);
    final pressPosition = Offset(viewport.center.dx, viewport.center.dy);
    await tester.longPressAt(pressPosition);
    await tester.pumpAndSettle();

    final copyButton = find.text('Copy');
    expect(copyButton, findsOneWidget);
    expect(
      (tester.getCenter(copyButton).dy - pressPosition.dy).abs(),
      lessThan(180),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('does not arm history loading before reaching the top', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _PaginationController(_MemoryStore(), manager)
      ..showState(
        timelineState(timeline: entries(0, 40), olderTurnsCursor: 'page-2'),
      );
    addTearDown(() async => manager.close());
    controller.onLoadOlder = () async {};

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final scrollViewFinder = find.byType(CustomScrollView);
    final scrollView = tester.widget<CustomScrollView>(scrollViewFinder);
    await _jumpToTranscriptStart(tester, scrollView.controller!);
    final position = scrollView.controller!.position;
    scrollView.controller!.jumpTo(
      (position.minScrollExtent + 240).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
    );
    await tester.pump();
    expect(position.pixels, greaterThan(position.minScrollExtent + 120));

    final rect = tester.getRect(scrollViewFinder);
    final gesture = await tester.startGesture(
      Offset(rect.center.dx, rect.top + 160),
    );
    await gesture.moveBy(const Offset(0, 100));
    await tester.pump();

    expect(position.pixels, greaterThan(position.minScrollExtent));
    expect(find.text('松开加载更多'), findsNothing);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(controller.loadOlderCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('continues a history pull that starts before the top', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _PaginationController(_MemoryStore(), manager)
      ..showState(
        timelineState(timeline: entries(0, 40), olderTurnsCursor: 'page-2'),
      );
    addTearDown(() async => manager.close());
    controller.onLoadOlder = () async {};

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final scrollViewFinder = find.byType(CustomScrollView);
    final scrollView = tester.widget<CustomScrollView>(scrollViewFinder);
    await _jumpToTranscriptStart(tester, scrollView.controller!);
    final position = scrollView.controller!.position;
    scrollView.controller!.jumpTo(
      (position.minScrollExtent + 120).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
    );
    await tester.pump();

    final rect = tester.getRect(scrollViewFinder);
    final gesture = await tester.startGesture(
      Offset(rect.center.dx, rect.top + 160),
    );
    await gesture.moveBy(const Offset(0, 420));
    await tester.pump();

    expect(find.text('松开加载更多'), findsOneWidget);
    expect(controller.loadOlderCalls, 0);

    await gesture.up();
    await tester.pumpAndSettle();
    expect(controller.loadOlderCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps the visible message anchored while loading older pages', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _PaginationController(_MemoryStore(), manager)
      ..showState(
        timelineState(timeline: entries(0, 40), olderTurnsCursor: 'page-2'),
      );
    addTearDown(() async => manager.close());
    controller.onLoadOlder = () async {
      controller.showState(controller.state.copyWith(olderTurnsLoading: true));
      await Future<void>.value();
      controller.showState(
        controller.state.copyWith(
          timeline: [...entries(-10, 10), ...controller.state.timeline],
          olderTurnsCursor: null,
          olderTurnsLoading: false,
        ),
      );
    };

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();
    final scrollView = tester.widget<CustomScrollView>(
      find.byType(CustomScrollView),
    );
    await _jumpToTranscriptStart(tester, scrollView.controller!);
    final beforeTop = tester.getTopLeft(find.text('消息 0')).dy;

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 120));
    await tester.pumpAndSettle();

    expect(controller.loadOlderCalls, 1);
    expect(controller.state.timeline.first.text, '消息 -10');
    expect(controller.state.timeline.length, 50);
    expect(find.text('消息 39'), findsNothing);
    expect(tester.getTopLeft(find.text('消息 0')).dy, closeTo(beforeTop, 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('retracts the older-page header without a one-frame jump', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _PaginationController(_MemoryStore(), manager)
      ..showState(
        timelineState(timeline: entries(0, 40), olderTurnsCursor: 'page-2'),
      );
    addTearDown(() async => manager.close());
    controller.onLoadOlder = () async {
      controller.showState(controller.state.copyWith(olderTurnsLoading: true));
      await Future<void>.delayed(const Duration(milliseconds: 120));
      controller.showState(
        controller.state.copyWith(
          timeline: [...entries(-10, 10), ...controller.state.timeline],
          olderTurnsCursor: null,
          olderTurnsLoading: false,
        ),
      );
    };

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final scrollViewFinder = find.byType(CustomScrollView);
    final scrollView = tester.widget<CustomScrollView>(scrollViewFinder);
    await _jumpToTranscriptStart(tester, scrollView.controller!);
    final restingTop = tester.getTopLeft(find.text('消息 0')).dy;

    await tester.drag(scrollViewFinder, const Offset(0, 120));
    await tester.pump(const Duration(milliseconds: 120));
    final retractStartTop = tester.getTopLeft(find.text('消息 0')).dy;
    expect(retractStartTop, closeTo(restingTop, 2));

    await tester.pump(const Duration(milliseconds: 16));
    final nextFrameTop = tester.getTopLeft(find.text('消息 0')).dy;
    expect(nextFrameTop, closeTo(retractStartTop, 2));

    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('消息 0')).dy, closeTo(restingTop, 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps the anchor across repeated older-page pulls', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _PaginationController(_MemoryStore(), manager)
      ..showState(
        timelineState(timeline: entries(0, 40), olderTurnsCursor: 'page-2'),
      );
    addTearDown(() async => manager.close());
    List<TimelineEntry> olderPage(int start) => [
      for (var index = start; index < start + 10; index += 1)
        TimelineEntry(
          id: 'timeline-$index',
          kind: TimelineKind.agentMessage,
          text:
              '消息 $index\n${List.filled(index.abs() % 4 + 1, '高度变化内容').join('\n')}',
        ),
    ];
    controller.onLoadOlder = () async {
      final page = controller.loadOlderCalls;
      controller.showState(controller.state.copyWith(olderTurnsLoading: true));
      await Future<void>.delayed(const Duration(milliseconds: 120));
      final olderStart = page == 1 ? -10 : -20;
      controller.showState(
        controller.state.copyWith(
          timeline: [...olderPage(olderStart), ...controller.state.timeline],
          olderTurnsCursor: page == 1 ? 'page-3' : null,
          olderTurnsLoading: false,
        ),
      );
    };

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final scrollViewFinder = find.byType(CustomScrollView);
    final scrollView = tester.widget<CustomScrollView>(scrollViewFinder);
    await _jumpToTranscriptStart(tester, scrollView.controller!);
    final beforeTop = tester.getTopLeft(find.text('消息 0')).dy;
    await tester.drag(scrollViewFinder, const Offset(0, 10000));
    await tester.pump();
    await tester.pump();
    expect(controller.loadOlderCalls, 1);
    expect(controller.state.olderTurnsLoading, isTrue);

    await tester.drag(
      scrollViewFinder,
      const Offset(0, 120),
      warnIfMissed: false,
    );
    await tester.pump();
    expect(controller.loadOlderCalls, 1);

    await tester.pumpAndSettle();
    expect(find.text('消息 0'), findsOneWidget);
    expect(tester.getTopLeft(find.text('消息 0')).dy, closeTo(beforeTop, 2));

    await _jumpToTranscriptStart(tester, scrollView.controller!);
    final secondAnchorText = olderPage(-10).first.text;
    final beforeSecondTop = tester.getTopLeft(find.text(secondAnchorText)).dy;

    await tester.drag(scrollViewFinder, const Offset(0, 120));
    await tester.pumpAndSettle();

    expect(controller.loadOlderCalls, 2);
    expect(find.text(secondAnchorText), findsOneWidget);
    expect(
      tester.getTopLeft(find.text(secondAnchorText)).dy,
      closeTo(beforeSecondTop, 2),
    );
    expect(find.text('消息 39'), findsNothing);

    await _jumpToTranscriptStart(tester, scrollView.controller!);
    await tester.drag(scrollViewFinder, const Offset(0, 120));
    await tester.pumpAndSettle();
    expect(controller.loadOlderCalls, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps position when repeated lazy-list extents change', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);

    List<TimelineEntry> variableEntries(int start, int count) => [
      for (var index = start; index < start + count; index += 1)
        TimelineEntry(
          id: 'variable-$index',
          kind: TimelineKind.agentMessage,
          text:
              '可变消息 $index\n'
              '${List.filled(index.abs() % 12 + 1, '不同高度的历史内容').join('\n')}',
        ),
    ];

    final manager = ServerConnectionManager();
    final pageSizes = <int>[24, 10, 29, 22, 36];
    var nextStart = 0;
    final controller = _PaginationController(_MemoryStore(), manager)
      ..showState(
        timelineState(
          timeline: variableEntries(0, 27),
          olderTurnsCursor: 'page-1',
        ),
      );
    addTearDown(() async => manager.close());
    controller.onLoadOlder = () async {
      final pageIndex = controller.loadOlderCalls - 1;
      final pageSize = pageSizes[pageIndex];
      nextStart -= pageSize;
      controller.showState(controller.state.copyWith(olderTurnsLoading: true));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      controller.showState(
        controller.state.copyWith(
          timeline: [
            ...variableEntries(nextStart, pageSize),
            ...controller.state.timeline,
          ],
          olderTurnsCursor: pageIndex == pageSizes.length - 1
              ? null
              : 'page-${pageIndex + 2}',
          olderTurnsLoading: false,
        ),
      );
    };

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pumpAndSettle();

    final scrollViewFinder = find.byType(CustomScrollView);
    final scrollView = tester.widget<CustomScrollView>(scrollViewFinder);
    expect(scrollView.center, isNotNull);

    for (var pageIndex = 0; pageIndex < pageSizes.length; pageIndex += 1) {
      await _jumpToTranscriptStart(tester, scrollView.controller!);
      final anchorText = controller.state.timeline.first.text;
      final anchorFinder = find.text(anchorText);
      expect(anchorFinder, findsOneWidget);
      final anchorTop = tester.getTopLeft(anchorFinder).dy;

      await tester.drag(scrollViewFinder, const Offset(0, 150));
      await tester.pumpAndSettle();

      expect(controller.loadOlderCalls, pageIndex + 1);
      expect(anchorFinder, findsOneWidget);
      expect(tester.getTopLeft(anchorFinder).dy, closeTo(anchorTop, 2));
      expect(scrollView.controller!.position.extentAfter, greaterThan(100));
    }

    expect(tester.takeException(), isNull);
  });

  testWidgets('renders the screenshot-style work timeline and composer', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 2.75;
    tester.view.physicalSize = const Size(1220, 2712);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async {
      await manager.close();
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    controller.showState(
      AppUiState(
        screen: AppScreen.work,
        activeThread: const AgentThread(
          id: 'thread-1',
          title: '安卓 Codex APP (3)',
          cwd: '/home/yan/ygy',
        ),
        activeAgentCapabilities: AgentCapabilities.codex,
        models: const [
          AgentModel(id: 'gpt-5.6', model: 'gpt-5.6', displayName: 'GPT-5.6'),
        ],
        selectedModel: 'gpt-5.6',
        selectedEffort: 'xhigh',
        tokenUsage: const TokenUsage(
          last: TokenUsageBreakdown(totalTokens: 36),
          modelContextWindow: 100,
        ),
        turnTiming: const TurnTiming(
          threadId: 'thread-1',
          startedAtMillis: 1786210800000,
          completedAtMillis: 1786210802000,
          stopped: true,
        ),
        timeline: const [
          TimelineEntry(
            id: 'assistant-1',
            kind: TimelineKind.agentMessage,
            text: '助手回复直接显示在背景上。',
          ),
          TimelineEntry(
            id: 'reasoning-1',
            kind: TimelineKind.reasoning,
            title: '思考过程',
            text: '这里是折叠的思考内容。',
          ),
          TimelineEntry(
            id: 'image-1',
            kind: TimelineKind.tool,
            title: '查看了图片',
            text: '/home/yan/ygy/example.png',
          ),
          TimelineEntry(
            id: 'command-1',
            kind: TimelineKind.command,
            status: 'completed',
            command: 'flutter test',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('安卓 Codex APP (3)'), findsOneWidget);
    expect(find.text('/home/yan/ygy'), findsOneWidget);
    expect(find.text('助手回复直接显示在背景上。'), findsOneWidget);
    expect(find.text('思考过程'), findsOneWidget);
    expect(find.text('查看了图片'), findsOneWidget);
    expect(find.text('/home/yan/ygy/example.png'), findsOneWidget);
    expect(find.text('运行了命令'), findsOneWidget);
    expect(find.text('完成'), findsNothing);
    expect(find.text('已停止  2s'), findsOneWidget);
    expect(find.text('描述任务'), findsOneWidget);
    expect(find.text('权限'), findsOneWidget);
    expect(find.text('36%'), findsOneWidget);
    expect(find.byIcon(Icons.add), findsOneWidget);
    expect(find.byIcon(Icons.arrow_upward_rounded), findsOneWidget);
    expect(find.byIcon(Icons.search), findsOneWidget);
    expect(find.byIcon(Icons.visibility), findsNWidgets(2));
    expect(tester.widget<Icon>(find.byIcon(Icons.search)).size, 17);
    expect(tester.widget<Icon>(find.byIcon(Icons.terminal)).size, 17);
    expect(
      tester.getSize(find.byKey(const Key('composer-attachment-menu'))),
      const Size.square(36),
    );
    await tester.tap(find.byKey(const Key('composer-attachment-menu')));
    await tester.pumpAndSettle();
    expect(find.text('拍照'), findsOneWidget);
    expect(find.byIcon(Icons.photo_camera_outlined), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byKey(const Key('composer-action-menu'))),
      const Size.square(36),
    );
    expect(
      tester
          .getSize(find.byKey(const Key('composer-permission-button')))
          .height,
      36,
    );
    final composerInput = tester.widget<TextField>(
      find.byKey(const Key('composer-input')),
    );
    expect(composerInput.decoration?.filled, isFalse);
    expect(composerInput.decoration?.border, InputBorder.none);
    expect(composerInput.decoration?.enabledBorder, InputBorder.none);
    expect(composerInput.decoration?.focusedBorder, InputBorder.none);
    expect(tester.takeException(), isNull);

    tester.view.physicalSize = const Size(873, 2048);
    controller.showState(
      controller.state.copyWith(
        models: const [
          AgentModel(
            id: 'gpt-5.6-terra-preview',
            model: 'gpt-5.6-terra-preview',
            displayName: 'GPT-5.6-Terra-Preview',
          ),
        ],
        selectedModel: 'gpt-5.6-terra-preview',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('5.6-Terra-Preview 极高'), findsOneWidget);
    final permissionRect = tester.getRect(
      find.byKey(const Key('composer-permission-button')),
    );
    final contextRect = tester.getRect(
      find.byKey(const Key('composer-context-usage')),
    );
    final modelRect = tester.getRect(
      find.byKey(const Key('composer-model-label')),
    );
    final sendRect = tester.getRect(find.byTooltip('发送'));
    expect(contextRect.left, greaterThanOrEqualTo(permissionRect.right));
    expect(modelRect.right, lessThanOrEqualTo(sendRect.left));
    expect(
      tester
          .renderObject<RenderParagraph>(
            find.byKey(const Key('composer-model-label')),
          )
          .didExceedMaxLines,
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Claude model switches preserve the reported context window', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 900);
    addTearDown(tester.view.reset);
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(manager.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    const initial = AppUiState(
      screen: AppScreen.work,
      selectedProfileId: 'claude-profile',
      profiles: [
        ServerProfile(
          id: 'claude-profile',
          agentModelSettings: {
            AgentKind.claudeCode: AgentModelSettings(
              customModels: [
                CustomModelDefinition(
                  modelId: 'custom-model',
                  contextWindowTokens: 80000,
                ),
              ],
            ),
          },
        ),
      ],
      activeThread: AgentThread(id: 'claude-context', title: '上下文回归'),
      activeAgent: AgentKind.claudeCode,
      activeAgentCapabilities: AgentCapabilities.claudeCode,
      models: [
        AgentModel(id: 'claude-opus-5-5', displayName: 'Claude Opus 5.5'),
        AgentModel(
          id: 'custom-model',
          isCustom: true,
          contextWindowTokens: 80000,
        ),
      ],
      selectedModel: 'claude-opus-5-5',
      tokenUsage: TokenUsage(
        last: TokenUsageBreakdown(inputTokens: 40000, totalTokens: 40000),
        modelContextWindow: 1000000,
      ),
    );
    controller.showState(initial);
    await tester.pumpAndSettle();
    expect(find.text('4%'), findsOneWidget);

    controller.showState(initial.copyWith(selectedModel: 'custom-model'));
    await tester.pumpAndSettle();
    expect(find.text('4%'), findsOneWidget);
    expect(find.text('50%'), findsNothing);
    await tester.tap(find.byKey(const Key('composer-context-usage')));
    await tester.pumpAndSettle();
    expect(find.textContaining('自定义参考上限 80.0k'), findsOneWidget);
    expect(find.textContaining('占用按 Claude Code 返回的上限计算'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    // The next CLI sample replaces the previous model's report. A missing
    // window remains unknown, even while a custom model has a reference limit.
    controller.showState(
      controller.state.copyWith(
        tokenUsage: const TokenUsage(
          last: TokenUsageBreakdown(totalTokens: 40000),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('?'), findsOneWidget);
    await tester.tap(find.byKey(const Key('composer-context-usage')));
    await tester.pumpAndSettle();
    expect(find.textContaining('上下文上限未知'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('model sheet and composer show only the selected effort', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 820);
    addTearDown(tester.view.reset);
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(manager.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    controller.showState(
      const AppUiState(
        screen: AppScreen.work,
        selectedProfileId: 'server',
        activeThread: AgentThread(id: 't', title: '档位'),
        activeAgentCapabilities: AgentCapabilities.codex,
        models: [
          AgentModel(
            id: 'capable',
            displayName: 'GPT-6.3-Astra',
            defaultEffort: 'high',
            efforts: ['low', 'high', 'ultra', 'persistent'],
          ),
          AgentModel(
            id: 'ordinary',
            displayName: 'Legacy',
            defaultEffort: 'low',
            efforts: ['low', 'high'],
          ),
        ],
        selectedModel: 'capable',
        selectedEffort: 'low',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('6.3-Astra 低'), findsOneWidget);
    await tester.tap(find.byKey(const Key('composer-model-button')));
    await tester.pumpAndSettle();
    final button = find.byKey(const ValueKey('persistent-mode-toggle'));
    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(controller.state.selectedEffort, 'persistent');
    expect(find.text('6.3-Astra 持续'), findsOneWidget);
    expect(find.text('6.3-Astra 低'), findsNothing);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(controller.state.selectedEffort, 'low');
    await tester.tap(find.text('Ultra'));
    await tester.pumpAndSettle();
    expect(find.text('6.3-Astra Ultra'), findsOneWidget);
    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Legacy'));
    await tester.pumpAndSettle();
    expect(button, findsNothing);
    expect(controller.state.selectedEffort, 'low');
    expect(find.text('Legacy 低'), findsOneWidget);
  });

  testWidgets(
    'the model sheet no longer offers a per-conversation sub-agent model',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(400, 900);
      addTearDown(tester.view.reset);
      final manager = ServerConnectionManager();
      final controller = _LayoutController(_MemoryStore(), manager);
      addTearDown(manager.close);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((ref) => controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      controller.showState(
        const AppUiState(
          screen: AppScreen.work,
          activeThread: AgentThread(id: 'subagent-thread', title: '子模型'),
          activeAgent: AgentKind.claudeCode,
          activeAgentCapabilities: AgentCapabilities.claudeCode,
          models: [
            AgentModel(id: 'claude-opus-5-5', displayName: 'Opus 5.5'),
            AgentModel(id: 'claude-haiku-4-5', displayName: 'Haiku 4.5'),
          ],
          selectedModel: 'claude-opus-5-5',
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('composer-model-button')));
      await tester.pumpAndSettle();

      // 子 Agent 模型只在设置页作为全局默认配置，对话内的选择区必须完全消失。
      expect(
        find.byKey(const ValueKey('thread-subagent-model-inherit')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('thread-subagent-model-claude-haiku-4-5')),
        findsNothing,
      );
      expect(find.text('子 Agent 使用的模型；思考强度跟随主模型。'), findsNothing);
      expect(find.text('跟随主模型'), findsNothing);
      // 主模型选择本身不受影响。
      expect(find.text('Opus 5.5'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  test('camera photo is prepared as an image attachment', () async {
    final directory = await Directory.systemTemp.createTemp(
      'work-camera-test-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final photoBytes = <int>[0xff, 0xd8, 0xff, 0xd9];
    final photo = File('${directory.path}/camera-photo.jpg');
    await photo.writeAsBytes(photoBytes);

    final upload = await cameraPhotoAttachment(XFile(photo.path));

    expect(upload.name, 'camera-photo.jpg');
    expect(upload.mimeType, 'image/jpeg');
    expect(upload.bytes, photoBytes);
  });

  test('image picker requests bounded compressed output', () async {
    final picker = _RecordingImagePicker();

    await pickCompressedGalleryImages(picker, limit: 3);
    await takeCompressedPhoto(picker);

    expect(picker.galleryMaxWidth, imageAttachmentMaxDimension);
    expect(picker.galleryMaxHeight, imageAttachmentMaxDimension);
    expect(picker.galleryQuality, imageAttachmentQuality);
    expect(picker.galleryLimit, 3);
    expect(picker.galleryMetadata, isFalse);
    expect(picker.cameraSource, ImageSource.camera);
    expect(picker.cameraMaxWidth, imageAttachmentMaxDimension);
    expect(picker.cameraMaxHeight, imageAttachmentMaxDimension);
    expect(picker.cameraQuality, imageAttachmentQuality);
    expect(picker.cameraMetadata, isFalse);
  });

  testWidgets('keeps completed sub-agent activities without composer summary', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async => manager.close());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    controller.showState(
      const AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'agents-thread', title: '子智能体'),
        activeAgentCapabilities: AgentCapabilities.codex,
        timeline: <TimelineEntry>[
          TimelineEntry(
            id: 'agent-a',
            kind: TimelineKind.subAgent,
            status: 'completed',
            turnId: 'turn-1',
            subAgentPath: 'team/check_workspace',
            subAgentThreadId: 'child-a',
          ),
          TimelineEntry(
            id: 'agent-b',
            kind: TimelineKind.subAgent,
            status: 'completed',
            turnId: 'turn-1',
            subAgentPath: 'team/check_time',
            subAgentThreadId: 'child-b',
          ),
          TimelineEntry(
            id: 'agent-c',
            kind: TimelineKind.subAgent,
            status: 'completed',
            turnId: 'turn-1',
            subAgentPath: 'team/check_system',
            subAgentThreadId: 'child-c',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('background-agents-toggle')), findsNothing);
    expect(find.text('3 个后台智能体'), findsNothing);
    expect(find.text('check workspace'), findsWidgets);
    expect(find.text('check time'), findsWidgets);
    expect(find.text('check system'), findsWidgets);
    expect(find.text('已完成'), findsNWidgets(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('multiple parent turns do not restore removed agent summary', (
    tester,
  ) async {
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async => manager.close());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    controller.showState(
      const AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'agents-thread'),
        activeTurnId: 'turn-current',
        running: true,
        activeAgentCapabilities: AgentCapabilities.codex,
        timeline: <TimelineEntry>[
          TimelineEntry(
            id: 'old-a',
            kind: TimelineKind.subAgent,
            status: 'completed',
            turnId: 'turn-old',
            subAgentThreadId: 'old-a',
          ),
          TimelineEntry(
            id: 'old-b',
            kind: TimelineKind.subAgent,
            status: 'completed',
            turnId: 'turn-old',
            subAgentThreadId: 'old-b',
          ),
          TimelineEntry(
            id: 'old-c',
            kind: TimelineKind.subAgent,
            status: 'completed',
            turnId: 'turn-old',
            subAgentThreadId: 'old-c',
          ),
          TimelineEntry(
            id: 'current-a',
            kind: TimelineKind.subAgent,
            status: 'running',
            turnId: 'turn-current',
            subAgentThreadId: 'current-a',
          ),
          TimelineEntry(
            id: 'current-b',
            kind: TimelineKind.subAgent,
            status: 'running',
            turnId: 'turn-current',
            subAgentThreadId: 'current-b',
          ),
          TimelineEntry(
            id: 'current-c',
            kind: TimelineKind.subAgent,
            status: 'running',
            turnId: 'turn-current',
            subAgentThreadId: 'current-c',
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('6 个后台智能体'), findsNothing);
    expect(find.byKey(const Key('background-agents-toggle')), findsNothing);
  });

  testWidgets(
    'does not show unconfirmed sub-agent attempts as background agents',
    (tester) async {
      final manager = ServerConnectionManager();
      final controller = _LayoutController(_MemoryStore(), manager);
      addTearDown(() async => manager.close());
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((ref) => controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      controller.showState(
        const AppUiState(
          screen: AppScreen.work,
          activeThread: AgentThread(id: 'agents-thread'),
          activeTurnId: 'turn-current',
          running: true,
          activeAgentCapabilities: AgentCapabilities.codex,
          timeline: <TimelineEntry>[
            TimelineEntry(
              id: 'attempt-a',
              kind: TimelineKind.subAgent,
              status: 'running',
              turnId: 'turn-current',
              subAgentPath: 'team/check_workspace',
              subAgentActivity: 'started',
            ),
            TimelineEntry(
              id: 'attempt-b',
              kind: TimelineKind.subAgent,
              status: 'running',
              turnId: 'turn-current',
              subAgentPath: 'team/check_time',
              subAgentActivity: 'started',
            ),
            TimelineEntry(
              id: 'attempt-c',
              kind: TimelineKind.subAgent,
              status: 'running',
              turnId: 'turn-current',
              subAgentPath: 'team/check_system',
              subAgentActivity: 'started',
            ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('3 个后台智能体'), findsNothing);
      expect(find.byKey(const Key('background-agents-toggle')), findsNothing);
      expect(find.text('准备中'), findsNWidgets(3));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('matches the original work menu and gates Debug logs', (
    tester,
  ) async {
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async {
      await manager.close();
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    const menuState = AppUiState(
      screen: AppScreen.work,
      activeThread: AgentThread(id: 'thread-menu', title: '菜单样式'),
      activeAgentCapabilities: AgentCapabilities.codex,
    );
    controller.showState(menuState);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('work-action-menu')));
    await tester.pumpAndSettle();
    expect(find.text('重命名'), findsOneWidget);
    expect(find.text('归档'), findsOneWidget);
    expect(find.text('设置目标'), findsOneWidget);
    expect(find.text('添加崩溃 / Debug 日志'), findsNothing);
    expect(find.byIcon(Icons.edit), findsOneWidget);
    expect(find.byIcon(Icons.archive), findsOneWidget);
    expect(find.byIcon(Icons.track_changes), findsOneWidget);
    expect(find.byType(PopupMenuDivider), findsNothing);
    final compactMenuWidth = tester.getRect(_popupItemForText('设置目标')).width;
    expect(compactMenuWidth, closeTo(168, 1));
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();

    controller.showState(menuState.copyWith(debugModeEnabled: true));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('work-action-menu')));
    await tester.pumpAndSettle();
    expect(find.text('添加崩溃 / Debug 日志'), findsOneWidget);
    expect(find.byIcon(Icons.bug_report), findsOneWidget);
    expect(find.byType(PopupMenuDivider), findsOneWidget);
    final debugMenuWidth = tester
        .getRect(_popupItemForText('添加崩溃 / Debug 日志'))
        .width;
    expect(debugMenuWidth, greaterThan(compactMenuWidth));
    expect(debugMenuWidth, lessThanOrEqualTo(232));
    expect(tester.takeException(), isNull);
  });

  testWidgets('anchors work popups like the original Android layout', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async => manager.close());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    controller.showState(
      const AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'popup-thread', title: '弹窗位置'),
        activeAgentCapabilities: AgentCapabilities.codex,
        tokenUsage: TokenUsage(
          last: TokenUsageBreakdown(totalTokens: 14_300),
          modelContextWindow: 258_000,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final topButton = find.byKey(const Key('work-action-menu'));
    final topButtonWidget = tester.widget<PopupMenuButton<String>>(topButton);
    expect(topButtonWidget.position, PopupMenuPosition.under);
    expect(topButtonWidget.popUpAnimationStyle, AnimationStyle.noAnimation);
    expect(
      topButtonWidget.constraints,
      const BoxConstraints(minWidth: 112, maxWidth: 232),
    );
    expect(topButtonWidget.color, const Color(0xFF303030));
    expect(topButtonWidget.shadowColor, Colors.black87);
    expect(topButtonWidget.elevation, 12);
    final topShape = topButtonWidget.shape! as RoundedRectangleBorder;
    expect(topShape.side.color, const Color(0xFF505050));
    final topButtonRect = tester.getRect(topButton);
    await tester.tap(topButton);
    await tester.pump();
    expect(find.text('重命名'), findsOneWidget);
    final topFirstItemRect = tester.getRect(_popupItemForText('重命名'));
    expect(
      topFirstItemRect.top,
      greaterThanOrEqualTo(topButtonRect.bottom + 8),
    );
    expect((topFirstItemRect.right - topButtonRect.right).abs(), lessThan(9));
    expect(topFirstItemRect.width, closeTo(168, 1));
    await tester.tapAt(const Offset(8, 400));
    await tester.pumpAndSettle();

    final attachmentButton = find.byKey(const Key('composer-attachment-menu'));
    final attachmentButtonWidget = tester.widget<PopupMenuButton<String>>(
      attachmentButton,
    );
    expect(
      attachmentButtonWidget.constraints,
      const BoxConstraints(minWidth: 112, maxWidth: 184),
    );
    expect(attachmentButtonWidget.color, const Color(0xFF303030));
    expect(attachmentButtonWidget.shadowColor, Colors.black87);
    expect(attachmentButtonWidget.elevation, 12);
    final attachmentShape =
        attachmentButtonWidget.shape! as RoundedRectangleBorder;
    expect(attachmentShape.side.color, const Color(0xFF505050));
    await tester.tap(attachmentButton);
    await tester.pump();
    expect(find.text('拍照'), findsOneWidget);
    expect(tester.getRect(_popupItemForText('拍照')).width, closeTo(168, 1));
    await tester.tapAt(const Offset(410, 300));
    await tester.pumpAndSettle();

    final composerButton = find.byKey(const Key('composer-action-menu'));
    final composerButtonWidget = tester.widget<PopupMenuButton<String>>(
      composerButton,
    );
    expect(
      composerButtonWidget.popUpAnimationStyle,
      AnimationStyle.noAnimation,
    );
    final composerButtonRect = tester.getRect(composerButton);
    await tester.tap(composerButton);
    await tester.pump();
    expect(find.text('选择模型'), findsOneWidget);
    final composerLastItemRect = tester.getRect(_popupItemForText('权限'));
    expect(
      composerLastItemRect.bottom,
      lessThanOrEqualTo(composerButtonRect.top - 28),
    );
    final composerFirstItemRect = tester.getRect(_popupItemForText('设置目标'));
    expect(
      (composerFirstItemRect.left - composerButtonRect.left).abs(),
      lessThan(9),
    );
    expect(composerFirstItemRect.width, lessThanOrEqualTo(150));
    await tester.tapAt(const Offset(410, 300));
    await tester.pumpAndSettle();

    final contextButton = find.byKey(const Key('composer-context-usage'));
    final contextButtonRect = tester.getRect(contextButton);
    await tester.tap(contextButton);
    await tester.pumpAndSettle();
    final contextItemRect = tester.getRect(_popupItemForText('背景信息窗口：'));
    expect(
      contextItemRect.bottom,
      lessThanOrEqualTo(contextButtonRect.top - 28),
    );
    expect(contextItemRect.center.dx, closeTo(contextButtonRect.center.dx, 1));
    expect(contextItemRect.width, closeTo(196, 1));
    expect(find.text('5% 已用（剩余 95%）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('opens adjacent URLs and previews linked remote images', (
    tester,
  ) async {
    const url = 'http://192.168.8.107/codex.apk';
    const imagePath =
        '/home/yan/ygy/codex-remote-android/.workflow-cache/emulator/'
        'latest-release.png';
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    final exporter = _TrackingFileExporter();
    String? loadedImagePath;
    final imageReloads = <bool>[];
    addTearDown(() async {
      await manager.close();
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(
          theme: buildCodexTheme(),
          home: WorkScreen(
            fileExporter: exporter,
            onLoadRemoteImage: (path, {onProgress, forceReload = false}) async {
              loadedImagePath = path;
              imageReloads.add(forceReload);
              return base64Decode(
                'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lE'
                'QVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
              );
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    controller.showState(
      const AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'thread-links', title: '链接'),
        timeline: [
          TimelineEntry(
            id: 'links-1',
            kind: TimelineKind.agentMessage,
            text:
                '已部署至 v2.18.3，测试 232/232 通过。\n\n'
                '[内网下载]($url)\n\n'
                '[竖屏验收截图]($imagePath)',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    final markdown = tester.widget<MarkdownBody>(find.byType(MarkdownBody));
    expect(markdown.selectable, isFalse);
    expect(find.byType(SelectionArea), findsWidgets);
    final versionText = _richTextContaining(tester, 'v2.18.3');
    final numberText = _richTextContaining(tester, '232/232');
    final linkText = _richTextContaining(tester, url);
    expect(versionText.selectionColor, codexSelection);
    expect(numberText.selectionColor, codexSelection);
    expect(linkText.selectionColor, codexSelection);
    expect(_contrastRatio(codexSelection, codexBackground), greaterThan(2));
    expect(_contrastRatio(codexSelection, codexText), greaterThan(4.5));
    expect(
      _contrastRatio(codexSelection, const Color(0xFF64B5F6)),
      greaterThan(3),
    );
    expect(_maybeLinkRecognizer(tester, '内网下载'), isNull);
    final visibleUrlRecognizer = _linkRecognizer(tester, url);
    visibleUrlRecognizer.onTap!();
    await tester.pumpAndSettle();
    expect(find.text('打开链接'), findsOneWidget);
    expect(find.text(url), findsWidgets);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    _linkRecognizer(tester, '竖屏验收截图').onTap!();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(loadedImagePath, imagePath);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(find.text('latest-release.png'), findsOneWidget);
    final previewImage = tester.widget<Image>(find.byType(Image));
    expect(previewImage.fit, BoxFit.contain);
    final resizedImage = previewImage.image as ResizeImage;
    expect(resizedImage.width, 2048);
    expect(resizedImage.height, 2048);
    expect(resizedImage.policy, ResizeImagePolicy.fit);
    expect(exporter.beginCalls, 0);
    await tester.tap(find.byTooltip('重新加载图片'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(imageReloads, [false, true]);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.tap(find.byTooltip('关闭图片'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('previews sandbox image links and captions only when tapped', (
    tester,
  ) async {
    const path = '/mnt/data/member-chat-preview/admin.png';
    const missing = '/mnt/data/member-chat-preview/mobile.png';
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    final exporter = _TrackingFileExporter();
    final loads = <String>[];
    addTearDown(manager.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(
          theme: buildCodexTheme(),
          home: WorkScreen(
            fileExporter: exporter,
            onLoadRemoteImage: (path, {onProgress, forceReload = false}) async {
              loads.add(path);
              if (path == missing) {
                throw const PathNotFoundException(
                  missing,
                  OSError('No such file', 2),
                );
              }
              return base64Decode(
                'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lE'
                'QVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
              );
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    controller.showState(
      const AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'sandbox-images'),
        timeline: [
          TimelineEntry(
            id: 'preview',
            kind: TimelineKind.agentMessage,
            text:
                '[查看原图](sandbox:$path)\n\n'
                '![管理员端站内聊天示意图](sandbox:$path)\n\n'
                '![会员手机端消息列表](sandbox:$missing)',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(loads, isEmpty);

    _linkRecognizer(tester, '查看原图').onTap!();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(loads, [path]);
    await tester.tap(find.byTooltip('关闭图片'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('管理员端站内聊天示意图'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(loads, [path, path]);
    await tester.tap(find.byTooltip('关闭图片'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('会员手机端消息列表'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(loads, [path, path, missing]);
    expect(find.textContaining('当前服务器找不到图片：$missing'), findsOneWidget);
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(find.text('打开链接'), findsNothing);
    expect(find.text('只支持打开 HTTP 或 HTTPS 链接'), findsNothing);
    expect(exporter.beginCalls, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows remote image byte progress for a linked preview', (
    tester,
  ) async {
    const imagePath = '/home/yan/screenshots/large-preview.png';
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    final pending = Completer<Uint8List>();
    void Function(int receivedBytes, int totalBytes)? reportProgress;
    addTearDown(() async {
      if (!pending.isCompleted) {
        pending.completeError(StateError('test disposed'));
      }
      await manager.close();
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(
          theme: buildCodexTheme(),
          home: WorkScreen(
            onLoadRemoteImage: (path, {onProgress, forceReload = false}) {
              expect(path, imagePath);
              reportProgress = onProgress;
              return pending.future;
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    controller.showState(
      const AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'thread-image-load', title: '图片加载'),
        timeline: [
          TimelineEntry(
            id: 'image-link',
            kind: TimelineKind.agentMessage,
            text: '[查看大图]($imagePath)',
          ),
        ],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    _linkRecognizer(tester, '查看大图').onTap!();
    await tester.pump();
    expect(
      find.byKey(const Key('remote-image-loading-overlay')),
      findsOneWidget,
    );
    expect(find.text('正在加载图片…'), findsOneWidget);
    expect(find.text('large-preview.png'), findsOneWidget);
    final indeterminate = tester.widget<LinearProgressIndicator>(
      find.byKey(const Key('remote-image-loading-progress')),
    );
    expect(indeterminate.value, isNull);

    reportProgress?.call(512, 1024);
    await tester.pump();
    expect(find.text('正在加载图片 50%'), findsOneWidget);
    expect(find.text('512 B / 1.0 KB'), findsOneWidget);
    final determinate = tester.widget<LinearProgressIndicator>(
      find.byKey(const Key('remote-image-loading-progress')),
    );
    expect(determinate.value, 0.5);

    pending.complete(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lE'
        'QVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('remote-image-loading-overlay')), findsNothing);
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.tap(find.byTooltip('关闭图片'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows the image loading overlay for cards and attachments', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);
    const cardPath = '/home/yan/screenshots/tool-preview.png';
    const attachmentPath = '/home/yan/uploads/message-photo.jpg';
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    final pendingLoads = <Completer<Uint8List>>[];
    final loadedPaths = <String>[];
    addTearDown(() async {
      for (final pending in pendingLoads) {
        if (!pending.isCompleted) {
          pending.completeError(StateError('test disposed'));
        }
      }
      await manager.close();
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(
          theme: buildCodexTheme(),
          home: WorkScreen(
            onLoadRemoteImage: (path, {onProgress, forceReload = false}) {
              loadedPaths.add(path);
              final pending = Completer<Uint8List>();
              pendingLoads.add(pending);
              return pending.future;
            },
          ),
        ),
      ),
    );
    controller.showState(
      const AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'thread-image-entry-points'),
        timeline: [
          TimelineEntry(
            id: 'tool-image',
            kind: TimelineKind.tool,
            title: '查看了图片',
            text: cardPath,
          ),
          TimelineEntry(
            id: 'user-image',
            kind: TimelineKind.userMessage,
            text: '图片附件',
            attachments: [
              MessageAttachment(
                name: 'message-photo.jpg',
                remotePath: attachmentPath,
                mimeType: 'image/jpeg',
              ),
            ],
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    final cardButton = find.byTooltip('查看图片');
    await tester.ensureVisible(cardButton);
    await tester.tap(cardButton);
    await tester.pump();
    expect(loadedPaths, [cardPath]);
    expect(
      find.byKey(const Key('remote-image-loading-overlay')),
      findsOneWidget,
    );
    expect(find.text('tool-preview.png'), findsOneWidget);
    pendingLoads.first.completeError(StateError('expected card failure'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('remote-image-loading-overlay')), findsNothing);
    await tester.pump(const Duration(seconds: 4));

    final attachmentLabel = find.text('message-photo.jpg');
    await tester.ensureVisible(attachmentLabel);
    await tester.tap(attachmentLabel);
    await tester.pump();
    expect(loadedPaths, [cardPath, attachmentPath]);
    expect(
      find.byKey(const Key('remote-image-loading-overlay')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('remote-image-loading-overlay')),
        matching: find.text('message-photo.jpg'),
      ),
      findsOneWidget,
    );
    pendingLoads.last.completeError(StateError('expected attachment failure'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byKey(const Key('remote-image-loading-overlay')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('expands reasoning and command details without changing rows', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 840);
    addTearDown(tester.view.reset);
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async {
      await manager.close();
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    controller.showState(
      const AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'thread-2', title: '详情'),
        timeline: [
          TimelineEntry(
            id: 'reasoning-2',
            kind: TimelineKind.reasoning,
            text: '展开后的思考内容',
          ),
          TimelineEntry(
            id: 'command-2',
            kind: TimelineKind.command,
            status: 'completed',
            command: 'echo details',
            output: 'command output',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('展开后的思考内容'), findsNothing);
    expect(find.text('echo details'), findsNothing);
    await tester.tap(find.text('思考过程'));
    await tester.pumpAndSettle();
    expect(find.text('展开后的思考内容'), findsOneWidget);
    final card = find.byKey(const Key('command-group-card'));
    final material = tester.widget<Material>(card);
    expect(material.color, codexRaised);
    expect(material.shape, isA<RoundedRectangleBorder>());
    final shape = material.shape! as RoundedRectangleBorder;
    expect(shape.side.style, BorderStyle.solid);
    expect(shape.side.width, greaterThan(0));
    final arrow = find.descendant(
      of: card,
      matching: find.byIcon(Icons.keyboard_arrow_down),
    );
    final cardRect = tester.getRect(card);
    expect(
      cardRect.right - tester.getCenter(arrow).dx,
      inInclusiveRange(8, 32),
    );
    // Tap the empty space beside the arrow, away from the title and icon.
    await tester.tapAt(cardRect.centerRight - const Offset(40, 0));
    await tester.pumpAndSettle();
    expect(find.text('echo details'), findsOneWidget);
    expect(find.text('Shell'), findsNothing);
    expect(find.text('command output'), findsNothing);
    await tester.tap(find.text('echo details'));
    await tester.pumpAndSettle();
    expect(find.text('Shell'), findsOneWidget);
    expect(find.text(r'$ echo details'), findsOneWidget);
    expect(find.text('command output'), findsOneWidget);
    await tester.ensureVisible(card);
    await tester.pumpAndSettle();
    await tester.tapAt(tester.getRect(card).centerRight - const Offset(40, 0));
    await tester.pumpAndSettle();
    expect(find.text('运行了命令'), findsOneWidget);
    expect(find.text('echo details'), findsNothing);
    expect(find.text('command output'), findsNothing);
  });

  testWidgets('distinguishes user messages without adding an identity label', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async => manager.close());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    controller.showState(
      const AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'thread-user-style', title: '消息样式'),
        timeline: [
          TimelineEntry(
            id: 'user-style-1',
            kind: TimelineKind.userMessage,
            text: '这是用户发送的内容',
          ),
          TimelineEntry(
            id: 'agent-style-1',
            kind: TimelineKind.agentMessage,
            text: '这是助手回复',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    final card = find.byKey(const Key('user-message-card-user-style-1'));
    final cardMaterial = tester.widget<Material>(card);
    final viewport = tester.getRect(find.byType(CustomScrollView));
    final cardRect = tester.getRect(card);
    expect(cardMaterial.color, const Color(0xFF2B3730));
    expect(cardRect.right, closeTo(viewport.right - 9, 1));
    expect(cardRect.width, lessThan(viewport.width));
    expect(find.text('你'), findsNothing);
  });

  testWidgets('animates expanded command details', (tester) async {
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async => manager.close());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    controller.showState(
      AppUiState(
        screen: AppScreen.work,
        activeThread: const AgentThread(
          id: 'thread-command-animation',
          title: '命令详情',
        ),
        timeline: [
          const TimelineEntry(
            id: 'command-animation-1',
            kind: TimelineKind.command,
            status: 'completed',
            command: 'sleep 10',
            output: 'done sleeping',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('运行了命令'));
    await tester.pump();
    await tester.tap(find.text('运行了命令'));
    await tester.pumpAndSettle();
    expect(find.text('sleep 10'), findsOneWidget);
    expect(find.text('done sleeping'), findsNothing);
    await tester.tap(find.text('sleep 10'));
    await tester.pump();
    expect(tester.hasRunningAnimations, isTrue);
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.hasRunningAnimations, isTrue);
    await tester.pump(const Duration(milliseconds: 150));
    expect(
      tester
          .widget<AnimatedSize>(
            find.byKey(const Key('command-details-animation')).first,
          )
          .duration,
      const Duration(milliseconds: 220),
    );
    expect(
      tester
          .widgetList<AnimatedRotation>(
            find.byKey(const Key('command-expand-arrow')),
          )
          .map((animation) => animation.turns),
      contains(0.5),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets(
    'shimmers only while commands run and never shows group result labels',
    (tester) async {
      final manager = ServerConnectionManager();
      final controller = _LayoutController(_MemoryStore(), manager);
      addTearDown(() async => manager.close());
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((ref) => controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      const completed = TimelineEntry(
        id: 'settled-command',
        turnId: 'test-turn',
        kind: TimelineKind.command,
        command: 'echo done',
        status: 'completed',
      );
      const running = TimelineEntry(
        id: 'shimmer-command',
        turnId: 'test-turn',
        kind: TimelineKind.command,
        command: 'echo active',
        status: 'running',
      );
      const initial = AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'shimmer-test-thread'),
        timeline: [completed, running],
      );
      Finder shimmerFor(String text) =>
          find.ancestor(of: find.text(text), matching: find.byType(ShaderMask));

      controller.showState(initial);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final activeGroup = find.text('正在运行 echo active');
      expect(shimmerFor('正在运行 echo active'), findsOneWidget);
      expect(find.text('运行中'), findsNothing);
      expect(find.text('echo active'), findsNothing);

      await _tapLiveHeader(tester, activeGroup);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(shimmerFor('正在运行 echo active'), findsOneWidget);
      expect(shimmerFor('echo active'), findsOneWidget);
      expect(shimmerFor('echo done'), findsNothing);
      expect(tester.hasRunningAnimations, isTrue);

      controller.showState(
        initial.copyWith(
          timeline: [
            completed,
            running.copyWith(status: 'failed'),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(shimmerFor('运行了命令'), findsNothing);
      expect(shimmerFor('echo active'), findsNothing);
      expect(find.text('失败'), findsOneWidget);

      final group = find.text('运行了命令');
      await tester.ensureVisible(group);
      await tester.pumpAndSettle();
      await _tapLiveHeader(tester, group);
      await tester.pumpAndSettle();
      expect(group, findsOneWidget);
      expect(find.text('失败'), findsNothing);
      expect(find.text('完成'), findsNothing);
    },
  );

  testWidgets(
    'shows native file actions and reveals their original shell output',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(420, 840);
      addTearDown(tester.view.reset);
      final manager = ServerConnectionManager();
      final controller = _LayoutController(_MemoryStore(), manager);
      addTearDown(() async => manager.close());
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appControllerProvider.overrideWith((ref) => controller)],
          child: MaterialApp(
            theme: buildCodexTheme(),
            home: const WorkScreen(),
          ),
        ),
      );
      const search = TimelineEntry(
        id: 'search',
        turnId: 'turn',
        kind: TimelineKind.command,
        status: 'inProgress',
        command: 'rg needle src',
        commandAction: CommandAction(
          kind: CommandActionKind.search,
          target: 'src',
          query: 'needle',
        ),
      );
      const state = AppUiState(
        screen: AppScreen.work,
        activeThread: AgentThread(id: 'actions-thread'),
        timeline: [
          TimelineEntry(
            id: 'read',
            turnId: 'turn',
            kind: TimelineKind.command,
            status: 'completed',
            command: 'cat main.dart',
            commandAction: CommandAction(
              kind: CommandActionKind.read,
              target: 'main.dart',
            ),
          ),
          TimelineEntry(
            id: 'list',
            turnId: 'turn',
            kind: TimelineKind.command,
            status: 'completed',
            command: 'ls lib',
            commandAction: CommandAction(
              kind: CommandActionKind.listFiles,
              target: 'lib',
            ),
          ),
          search,
        ],
      );
      controller.showState(state);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      const activeLabel = '正在搜索 “needle”（src）';
      final active = find.text(activeLabel);
      expect(active, findsOneWidget);
      await _tapLiveHeader(tester, active);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(
        find.ancestor(of: active, matching: find.byType(ShaderMask)),
        findsNWidgets(2),
      );
      Finder rowIcon(String label, IconData icon) => find.descendant(
        of: find.ancestor(of: find.text(label), matching: find.byType(InkWell)),
        matching: find.byIcon(icon),
      );
      expect(
        rowIcon('已读取 main.dart', Icons.menu_book_outlined),
        findsOneWidget,
      );
      expect(rowIcon('已列出 lib 中的文件', Icons.folder_outlined), findsOneWidget);
      controller.showState(
        state.copyWith(
          timeline: [
            ...state.timeline.take(2),
            search.copyWith(status: 'completed', output: 'src/foo:needle'),
          ],
        ),
      );
      await tester.pumpAndSettle();
      const resultLabel = '已在 src 中搜索“needle”';
      expect(rowIcon(resultLabel, Icons.search), findsOneWidget);
      expect(find.text('运行了命令'), findsOneWidget);
      expect(find.text('Shell'), findsNothing);
      await tester.tap(find.text(resultLabel));
      await tester.pumpAndSettle();
      expect(find.text('Shell'), findsOneWidget);
      expect(find.text(r'$ rg needle src'), findsOneWidget);
      expect(find.text('src/foo:needle'), findsOneWidget);
    },
  );

  testWidgets('groups only adjacent commands from the same turn', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 840);
    addTearDown(tester.view.reset);
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async => manager.close());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    controller.showState(
      AppUiState(
        screen: AppScreen.work,
        activeThread: const AgentThread(id: 'thread-command-spacing'),
        timeline: [
          for (var index = 0; index < 4; index += 1)
            TimelineEntry(
              id: 'command-spacing-$index',
              turnId: 'turn-1',
              kind: TimelineKind.command,
              status: 'completed',
              command: 'echo $index',
            ),
          const TimelineEntry(
            id: 'command-new-turn',
            turnId: 'turn-2',
            kind: TimelineKind.command,
            status: 'completed',
            command: 'echo new turn',
          ),
          const TimelineEntry(
            id: 'status-update',
            turnId: 'turn-2',
            kind: TimelineKind.agentMessage,
            text: '中间回复',
          ),
          const TimelineEntry(
            id: 'command-after-update',
            turnId: 'turn-2',
            kind: TimelineKind.command,
            status: 'completed',
            command: 'echo after update',
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();

    final groups = find.text('运行了命令');
    expect(groups, findsNWidgets(3));
    expect(find.textContaining('echo'), findsNothing);
    expect(find.text('中间回复'), findsOneWidget);
    // The transcript's sliver builds from the bottom; use visual order here.
    final topGroup = [for (var index = 0; index < 3; index++) groups.at(index)]
      ..sort(
        (left, right) =>
            tester.getTopLeft(left).dy.compareTo(tester.getTopLeft(right).dy),
      );
    await tester.tap(topGroup.first);
    await tester.pumpAndSettle();
    final rects = [
      for (var index = 0; index < 4; index += 1)
        tester.getRect(find.text('echo $index')),
    ];
    for (var index = 1; index < rects.length; index += 1) {
      final gap = rects[index].top - rects[index - 1].top;
      expect(gap, greaterThan(0));
      expect(gap, lessThanOrEqualTo(44));
    }
    expect(find.text('echo new turn'), findsNothing);
    expect(find.text('echo after update'), findsNothing);
    expect(find.text('Shell'), findsNothing);
  });

  testWidgets('keeps live command details open across updates on a narrow view', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 840);
    addTearDown(tester.view.reset);
    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async => manager.close());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    const command =
        'echo a-very-long-unbroken-command-argument-that-does-not-fit-on-a-mobile-display';
    const first = TimelineEntry(
      id: 'live-command-1',
      turnId: 'live-turn',
      kind: TimelineKind.command,
      status: 'running',
      command: command,
      output: 'First output chunk',
    );
    const second = TimelineEntry(
      id: 'live-command-2',
      turnId: 'live-turn',
      kind: TimelineKind.command,
      status: 'completed',
      command: 'echo next',
      output: 'Next command output',
    );
    const initial = AppUiState(
      screen: AppScreen.work,
      activeThread: AgentThread(id: 'live-command-thread'),
      timeline: [first],
    );
    controller.showState(initial);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final runningGroup = find.text('正在运行 $command');
    await _tapLiveHeader(tester, runningGroup);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final preview = find.text(command);
    expect(tester.widget<Text>(preview).maxLines, 1);
    expect(tester.widget<Text>(preview).overflow, TextOverflow.ellipsis);
    await tester.tap(preview);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('First output chunk'), findsOneWidget);

    controller.showState(initial.copyWith(timeline: [first, second]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(runningGroup, findsOneWidget);
    expect(find.text('echo next'), findsOneWidget);
    expect(find.text('Next command output'), findsNothing);
    expect(find.text('First output chunk'), findsOneWidget);

    controller.showState(
      initial.copyWith(
        timeline: [
          first.copyWith(status: 'completed', output: 'Final command output'),
          second,
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('运行了命令'), findsOneWidget);
    expect(find.text('运行中'), findsNothing);
    expect(find.text('Final command output'), findsOneWidget);
    expect(find.text('Shell'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('renders original file-change cards and opens the full diff', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 2.75;
    tester.view.physicalSize = const Size(1220, 2712);
    addTearDown(tester.view.reset);

    final manager = ServerConnectionManager();
    final controller = _LayoutController(_MemoryStore(), manager);
    addTearDown(() async {
      await manager.close();
    });
    await tester.pumpWidget(
      ProviderScope(
        overrides: [appControllerProvider.overrideWith((ref) => controller)],
        child: MaterialApp(theme: buildCodexTheme(), home: const WorkScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    const settled = AppUiState(
      screen: AppScreen.work,
      activeThread: AgentThread(
        id: 'thread-files',
        title: '文件修改',
        cwd: '/home/yan/ygy',
      ),
      aggregateDiff: '@@ -1 +1 @@\n-old\n+new',
      timeline: [
        TimelineEntry(
          id: 'files-1',
          kind: TimelineKind.fileChange,
          status: 'completed',
          changes: [
            FileChange(
              path: '/tmp/a.dart',
              diff:
                  'diff --git a/tmp/a.dart b/tmp/a.dart\n'
                  '--- a/tmp/a.dart\n'
                  '+++ b/tmp/a.dart\n'
                  '@@ -1 +1 @@\n'
                  '-old\n'
                  '+new',
            ),
            FileChange(path: '/tmp/b.dart', diff: '+line'),
            FileChange(path: '/tmp/c.dart', diff: '-line'),
            FileChange(path: '/tmp/d.dart', diff: '+line'),
          ],
        ),
      ],
    );
    final fileItem = settled.timeline.single;
    controller.showState(
      settled.copyWith(timeline: [fileItem.copyWith(status: 'inProgress')]),
    );
    await tester.pump();
    expect(find.text('正在编辑文件'), findsOneWidget);
    expect(
      find.ancestor(of: find.text('正在编辑文件'), matching: find.byType(ShaderMask)),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.edit_outlined), findsNWidgets(4));
    controller.showState(
      settled.copyWith(timeline: [fileItem.copyWith(status: 'failed')]),
    );
    await tester.pumpAndSettle();
    expect(find.text('编辑文件 · 失败'), findsOneWidget);
    expect(find.text('正在编辑文件'), findsNothing);
    controller.showState(settled);
    await tester.pumpAndSettle();

    expect(find.text('已编辑 4 个文件'), findsOneWidget);
    expect(find.text('再显示 1 个文件'), findsOneWidget);
    expect(find.text('工作区差异'), findsOneWidget);
    await tester.tap(find.text('/tmp/a.dart'));
    await tester.pumpAndSettle();
    expect(find.text('文件差异'), findsOneWidget);
    expect(find.text('/tmp/a.dart'), findsOneWidget);
    expect(find.text('-old'), findsOneWidget);
    expect(find.text('+new'), findsOneWidget);
    expect(
      tester.widget<Text>(find.text('+new')).style?.color,
      const Color(0xFFB3E6BC),
    );
    expect(
      tester
          .widget<Container>(find.byKey(const ValueKey('diff-line-added-5')))
          .color,
      const Color(0xFF17351E),
    );
    expect(
      tester.widget<Text>(find.text('-old')).style?.color,
      const Color(0xFFF4B1B5),
    );
    expect(
      tester
          .widget<Container>(find.byKey(const ValueKey('diff-line-removed-4')))
          .color,
      const Color(0xFF3B1D20),
    );
    expect(
      tester.widget<Text>(find.text('@@ -1 +1 @@')).style?.color,
      const Color(0xFFAFCBF1),
    );
    expect(
      tester.widget<Text>(find.text('+++ b/tmp/a.dart')).style?.color,
      codexMuted,
    );
    expect(find.byType(SelectionArea), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
