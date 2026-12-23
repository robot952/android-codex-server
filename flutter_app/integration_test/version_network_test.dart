import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/ui/thread_list_and_lifecycle_test.dart'
    show verifyVersionNetwork;
import '../test/ui/work_screen_layout_test.dart' show verifyCodexModelPicker;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Use a temporary version proxy above the Android keyboard',
    (tester) => verifyVersionNetwork(tester, saved: '', onDevice: true),
  );
  testWidgets(
    'Select Ultra and explicitly add an extra Codex model',
    verifyCodexModelPicker,
  );
}
