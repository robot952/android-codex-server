import 'package:codex_remote/src/app/codex_remote_app.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _message =
    'Codex is ignoring 1 unrecognized configuration setting.\n'
    '  user (/fixture/config.toml): `legacy_setting` is ignored.';

Future<void> _show(WidgetTester tester) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => ScaffoldMessenger.of(context).showSnackBar(
              buildCodexConfigNoticeSnackBar(context, _message),
              // Isolate the visible duration from entrance/exit animations.
              snackBarAnimationStyle: AnimationStyle.noAnimation,
            ),
            child: const Text('显示提示'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('显示提示'));
  await tester.pump();
}

void main() {
  testWidgets('带详情操作的配置提示显示三秒后自动消失', (tester) async {
    await _show(tester);
    expect(find.text('Codex 忽略了未识别的配置项。'), findsOneWidget);
    expect(find.text('详情'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2999));
    expect(find.byType(SnackBar), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('三秒内点详情可查看完整提示，弹窗不会随提示条消失', (tester) async {
    await _show(tester);
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(find.text('详情'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('Codex 配置提示'), findsOneWidget);
    expect(find.text(_message), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });
}
