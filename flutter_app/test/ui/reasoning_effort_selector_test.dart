import 'package:codex_remote/src/ui/reasoning_effort_selector.dart';
import 'package:codex_remote/src/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final _slider = find.byKey(const ValueKey('reasoning-effort-slider'));
final _thumb = find.byKey(const ValueKey('reasoning-effort-thumb'));
final _infinity = find.byKey(const ValueKey('persistent-mode-toggle'));
final _stars = find.byKey(const ValueKey('persistent-effort-track'));

Future<List<String>> _mount(
  WidgetTester tester, {
  String initial = 'medium',
  double width = 360,
  bool persistentAvailable = false,
  List<String> options = const ['low', 'medium', 'high', 'ultra'],
  Set<String> disabled = const {},
}) async {
  var value = initial;
  final changes = <String>[];
  await tester.pumpWidget(
    MaterialApp(
      theme: buildCodexTheme(),
      home: Scaffold(
        body: StatefulBuilder(
          builder: (context, setState) => Center(
            child: SizedBox(
              width: width,
              child: ReasoningEffortSelector(
                value: value,
                options: options,
                headerLabel: '思考强度',
                persistentAvailable: persistentAvailable,
                disabledOptions: disabled,
                resetValue: 'high',
                onChanged: (next) {
                  changes.add(next);
                  setState(() => value = next);
                },
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 300));
  return changes;
}

Finder _label(String name) =>
    find.descendant(of: _slider, matching: find.text(name));

void main() {
  testWidgets(
    'only the white thumb starts a drag, other levels still accept taps',
    (tester) async {
      final changes = await _mount(tester);
      expect(_infinity, findsNothing);
      final before = tester.getRect(_thumb);
      await tester.dragFrom(
        tester.getCenter(_label('低')),
        const Offset(220, 0),
      );
      await tester.dragFrom(
        before.topLeft + const Offset(1, 1),
        const Offset(125, 0),
      );
      await tester.pumpAndSettle();
      expect(tester.getRect(_thumb), before);
      expect(changes, isEmpty);
      await tester.tap(_label('高'));
      await tester.pumpAndSettle();
      expect(changes, ['high']);
    },
  );

  testWidgets(
    'thumb moves by fractions of a step, reverses and commits once on release',
    (tester) async {
      final changes = await _mount(tester);
      final start = tester.getCenter(_thumb);
      final step = tester.getSize(_slider).width / 4;
      final gesture = await tester.startGesture(start);
      for (final fraction in [0.06, 0.31, 0.38, 0.52, 1.2, 0.1, -0.6]) {
        await gesture.moveTo(start + Offset(step * fraction, 0));
        await tester.pump();
        expect(
          tester.getCenter(_thumb).dx,
          closeTo(start.dx + step * fraction, 0.1),
        );
        expect(changes, isEmpty);
      }
      await gesture.up();
      await tester.pumpAndSettle();
      expect(changes, ['low']);
      expect(tester.getCenter(_thumb).dx, closeTo(start.dx - step, 0.1));
    },
  );

  testWidgets(
    'cancelled drag and a disabled target leave the selection unchanged',
    (tester) async {
      final changes = await _mount(tester, disabled: {'high'});
      final start = tester.getCenter(_thumb);
      final gesture = await tester.startGesture(start);
      await gesture.moveBy(const Offset(185, 0));
      await tester.pump();
      await gesture.cancel();
      await tester.pumpAndSettle();
      expect(tester.getCenter(_thumb), start);
      await tester.drag(_thumb, const Offset(90, 0));
      await tester.pumpAndSettle();
      expect(tester.getCenter(_thumb), start);
      expect(changes, isEmpty);
    },
  );

  testWidgets('thumb reaches both track ends on phone and wide layouts', (
    tester,
  ) async {
    for (final (width, supported) in [
      (360.0, false),
      (360.0, true),
      (608.0, false),
      (608.0, true),
    ]) {
      final changes = await _mount(
        tester,
        width: width,
        persistentAvailable: supported,
        options: const ['low', 'medium', 'high', 'xhigh', 'max', 'ultra'],
      );
      List<Color> colors() {
        final track = tester.widget<Container>(
          find.byKey(const ValueKey('reasoning-effort-track-fill')),
        );
        return ((track.decoration! as BoxDecoration).gradient!
                as LinearGradient)
            .colors;
      }

      final normal = colors();
      await tester.drag(_thumb, const Offset(1500, 0));
      await tester.pumpAndSettle();
      expect(changes, ['ultra']);
      expect(colors(), isNot(normal));
      expect(colors().first, const Color(0xff6077ea));
      final thumb = tester.getRect(_thumb);
      final label = tester.getRect(_label('Ultra'));
      final slider = tester.getRect(_slider);
      expect(thumb.right, closeTo(slider.right, 0.1));
      expect(thumb.center.dx, closeTo(label.center.dx, 0.1));
      expect(thumb.left, lessThan(label.left));
      expect(thumb.right, greaterThan(label.right));
      await tester.drag(_thumb, const Offset(-1500, 0));
      await tester.pumpAndSettle();
      expect(changes, ['ultra', 'low']);
      expect(tester.getRect(_thumb).left, closeTo(slider.left, 0.1));
      expect(
        tester.getCenter(_thumb).dx,
        closeTo(tester.getCenter(_label('低')).dx, 0.1),
      );
      await tester.tap(_label('Ultra'));
      await tester.pumpAndSettle();
      expect(tester.getRect(_thumb), thumb);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
    'separate infinity button joins the star track and replaces Ultra',
    (tester) async {
      final changes = await _mount(
        tester,
        initial: 'ultra',
        persistentAvailable: true,
      );
      final button = tester.getRect(_infinity);
      final track = tester.getRect(_slider);
      expect(button.left, greaterThan(track.right));
      await tester.tap(_infinity);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 70));
      expect(
        tester.getRect(_stars).right,
        inExclusiveRange(track.right, button.right),
      );
      await tester.pump(const Duration(milliseconds: 230));
      expect(changes, ['persistent']);
      expect(find.text('持续'), findsOneWidget);
      expect(_thumb.hitTestable(), findsNothing);
      expect(tester.getRect(_stars).right, button.right);
      expect(tester.getRect(_stars).left, track.left);
      expect(tester.getRect(_infinity), button);
      await tester.tap(_infinity);
      await tester.pumpAndSettle();
      expect(changes, ['persistent', 'ultra']);
      expect(find.text('持续'), findsNothing);
      expect(_thumb.hitTestable(), findsOneWidget);
      expect(tester.getRect(_slider), track);
    },
  );

  testWidgets(
    'bubbles move in the merged bar without moving the button or rebuilding it',
    (tester) async {
      final changes = await _mount(
        tester,
        initial: 'persistent',
        persistentAvailable: true,
      );
      final bubbles = find.byKey(const ValueKey('persistent-bubbles'));
      final button = tester.getRect(_infinity);
      final layer = tester.widget<CustomPaint>(bubbles);
      Offset firstBubble() {
        late Offset center;
        expect(
          bubbles,
          paints..something((name, args) {
            if (name != #drawCircle) return false;
            center = args.first as Offset;
            return true;
          }),
        );
        return center;
      }

      final before = firstBubble();
      await tester.pump(const Duration(milliseconds: 500));
      final after = firstBubble();
      expect((after - before).distance, greaterThan(8));
      expect(tester.widget<CustomPaint>(bubbles), same(layer));
      expect(tester.getRect(_infinity), button);
      expect(changes, isEmpty);
      await tester.tap(_infinity);
      await tester.pumpAndSettle();
      expect(bubbles, findsNothing);
      expect(tester.binding.transientCallbackCount, 0);
    },
  );

  testWidgets('opening on persistent exits to the model default', (
    tester,
  ) async {
    final changes = await _mount(
      tester,
      initial: 'persistent',
      persistentAvailable: true,
    );
    expect(tester.getRect(_stars).right, tester.getRect(_infinity).right);
    await tester.tap(_infinity);
    await tester.pumpAndSettle();
    expect(changes, ['high']);
  });
}
