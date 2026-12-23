import 'dart:io';

import 'package:codex_remote/src/platform/windows_local_server_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

void main() {
  test('attachment preflight requires a connected Windows host', () async {
    final client = WindowsLocalServerClient();
    await client.checkRemoteAttachments([]);
    await expectLater(
      client.checkRemoteAttachments([path.absolute('image.png')]),
      throwsStateError,
    );
  });

  test(
    'Windows attachment preflight is read-only and rejects unusable files',
    () async {
      final client = WindowsLocalServerClient();
      await client.connect(localWindowsProfile());
      addTearDown(client.disconnect);
      final root = await Directory.systemTemp.createTemp('attachment-check-');
      addTearDown(() => root.delete(recursive: true));
      final image = File(path.join(root.path, 'image.png'));
      await image.writeAsBytes([1, 2, 3]);
      final empty = await File(path.join(root.path, 'empty')).create();
      final missing = File(path.join(root.path, 'missing'));
      await client.checkRemoteAttachments([image.path, image.path]);
      for (final invalid in [root.path, empty.path, missing.path]) {
        await expectLater(
          client.checkRemoteAttachments([image.path, invalid]),
          throwsStateError,
        );
      }
      expect(await image.readAsBytes(), [1, 2, 3]);
      expect(await missing.exists(), isFalse);
    },
    skip: !Platform.isWindows,
  );
}
