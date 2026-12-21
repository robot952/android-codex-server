import 'package:codex_remote/src/ui/reasoning_effort_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('drag changes one effort step at a time and mode toggles alone', (
    tester,
  ) async {
    var value = 'low';
    var persistent = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => Center(
              child: SizedBox(
                width: 360,
                child: ReasoningEffortSelector(
                  value: value,
                  options: const ['low', 'medium', 'high', 'ultra'],
                  labelBuilder: (effort) => effort,
                  onChanged: (effort) => setState(() => value = effort),
                  persistentAvailable: true,
                  persistentEnabled: persistent,
                  onPersistentChanged: (enabled) =>
                      setState(() => persistent = enabled),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final slider = find.byKey(const ValueKey('reasoning-effort-slider'));
    final stepWidth = tester.getSize(slider).width / 4;
    await tester.drag(slider, Offset(stepWidth + 3, 0));
    await tester.pumpAndSettle();
    expect(value, 'medium');

    await tester.drag(slider, Offset(-stepWidth - 3, 0));
    await tester.pumpAndSettle();
    expect(value, 'low');

    await tester.tap(find.byKey(const ValueKey('persistent-mode-toggle')));
    await tester.pumpAndSettle();
    expect(persistent, isTrue);
    expect(value, 'low');
  });

  testWidgets('Ultra changes the effort track to its purple gradient', (
    tester,
  ) async {
    Future<List<Color>> trackColors(String value) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              child: ReasoningEffortSelector(
                value: value,
                options: const ['low', 'medium', 'ultra'],
                onChanged: (_) {},
              ),
            ),
          ),
        ),
      );
      final track = tester.widget<AnimatedContainer>(
        find.byKey(const ValueKey('reasoning-effort-track-fill')),
      );
      final decoration = track.decoration! as BoxDecoration;
      return (decoration.gradient! as LinearGradient).colors;
    }

    final standard = await trackColors('medium');
    final ultra = await trackColors('ultra');
    expect(standard, isNot(ultra));
    expect(standard.first, const Color(0xff3479c9));
    expect(ultra.first, const Color(0xff6077ea));
  });

  testWidgets('drag previews locally, commits once, and clamps at both ends', (
    tester,
  ) async {
    var value = 'medium';
    final committed = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => Center(
              child: SizedBox(
                width: 360,
                child: ReasoningEffortSelector(
                  value: value,
                  options: const ['low', 'medium', 'high', 'ultra'],
                  labelBuilder: (effort) => effort,
                  onChanged: (effort) {
                    committed.add(effort);
                    setState(() => value = effort);
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final slider = find.byKey(const ValueKey('reasoning-effort-slider'));
    final stepWidth = tester.getSize(slider).width / 4;
    final gesture = await tester.startGesture(tester.getCenter(slider));
    await gesture.moveBy(Offset(stepWidth * 1.2, 0));
    await tester.pump();
    expect(committed, isEmpty);
    await gesture.moveBy(Offset(-stepWidth * 1.2, 0));
    await tester.pump();
    final centeredThumb = tester.getRect(
      find.byKey(const ValueKey('reasoning-effort-thumb')),
    );
    final mediumLabel = tester.getRect(
      find.descendant(of: slider, matching: find.text('medium')),
    );
    expect(
      (centeredThumb.center.dx - mediumLabel.center.dx).abs(),
      lessThan(1),
    );

    await gesture.moveBy(Offset(stepWidth * 10, 0));
    await tester.pump();
    final thumb = tester.getRect(
      find.byKey(const ValueKey('reasoning-effort-thumb')),
    );
    final ultraLabel = tester.getRect(
      find.descendant(of: slider, matching: find.text('ultra')),
    );
    expect((thumb.center.dx - ultraLabel.center.dx).abs(), lessThan(1));
    expect(thumb.left, lessThanOrEqualTo(ultraLabel.left));
    expect(thumb.right, greaterThanOrEqualTo(ultraLabel.right));

    await gesture.up();
    await tester.pumpAndSettle();
    expect(value, 'ultra');
    expect(committed, ['ultra']);

    await tester.drag(slider, Offset(-stepWidth * 20, 0));
    await tester.pumpAndSettle();
    expect(value, 'low');
    await tester.drag(slider, Offset(stepWidth * 20, 0));
    await tester.pumpAndSettle();
    expect(value, 'ultra');
    expect(tester.takeException(), isNull);
  });
}
