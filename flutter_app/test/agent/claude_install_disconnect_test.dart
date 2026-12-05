import 'dart:convert';
import 'dart:io';

import 'package:codex_remote/src/agent/claude_code_bootstrap.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'a dropped SSH parent stops the first install and releases the lock',
    () async {
      final home = await Directory.systemTemp.createTemp('claude-drop-');
      addTearDown(() => home.delete(recursive: true));
      final tools = Directory('${home.path}/tools');
      await tools.create();
      for (final name in [
        'bash',
        'dirname',
        'mkdir',
        'mktemp',
        'flock',
        'sleep',
        'rm',
        'rmdir',
        'touch',
      ]) {
        await Link('${tools.path}/$name').create('/usr/bin/$name');
      }
      // The install stops inside its initial HTTPS transfer, before Node is used
      // to publish the bridge. No real CLI, network, or credentials are needed.
      final node = File('${tools.path}/node');
      await node.writeAsString('#!/bin/sh\nexit 0\n');
      final curl = File('${tools.path}/curl');
      await curl.writeAsString(r'''#!/bin/sh
touch "$HOME/download-started"
sleep 12
touch "$HOME/download-completed"
exit 1
''');
      await Process.run('chmod', ['700', node.path, curl.path]);
      final sshParent = await Process.start('/usr/bin/sleep', ['60']);
      addTearDown(() {
        sshParent.kill();
      });
      final install = await Process.start(
        '/usr/bin/setsid',
        ['--wait', '/bin/sh', '-s'],
        includeParentEnvironment: false,
        environment: {
          'HOME': home.path,
          'PATH': tools.path,
          'CODEX_REMOTE_SSH_PID': '${sshParent.pid}',
        },
      );
      addTearDown(() {
        install.kill();
      });
      final output = install.stdout.transform(utf8.decoder).join();
      final error = install.stderr.transform(utf8.decoder).join();
      // Do not await stdin.close until the shell finishes: sh reads its next
      // compound command only after the current one finishes.
      install.stdin.write(
        ClaudeCodeBootstrap.installScript(bridgeSource: 'sample'),
      );
      final closed = install.stdin.close();
      final marker = File('${home.path}/download-started');
      final deadline = DateTime.now().add(const Duration(seconds: 6));
      while (!await marker.exists() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(await marker.exists(), isTrue);
      sshParent.kill();
      await sshParent.exitCode;
      final code = await install.exitCode.timeout(const Duration(seconds: 5));
      await closed;
      expect(code, isNot(0), reason: '${await output} ${await error}');
      expect(await File('${home.path}/download-completed').exists(), isFalse);
      expect(
        await File(
          '${home.path}/.local/bin/codex-remote-claude-bridge',
        ).exists(),
        isFalse,
      );
      final lock =
          '${home.path}/.local/share/codex-remote/claude/.install.lock';
      expect(
        (await Process.run('/usr/bin/flock', [
          '-n',
          lock,
          '/usr/bin/true',
        ])).exitCode,
        0,
      );
    },
    skip:
        !Platform.isLinux ||
        !File('/usr/bin/setsid').existsSync() ||
        !File('/usr/bin/flock').existsSync(),
  );
}
