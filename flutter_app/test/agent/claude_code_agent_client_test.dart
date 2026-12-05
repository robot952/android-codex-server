import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:codex_remote/src/agent/claude_code_agent_client.dart';
import 'package:codex_remote/src/agent/claude_code_bootstrap.dart';
import 'package:codex_remote/src/agent/claude_code_bridge_asset.dart';
import 'package:codex_remote/src/agent/codex_agent_client.dart';
import 'package:codex_remote/src/agent/remote_bootstrap.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';

// These execute the installer for Linux SSH servers, including flock and
// sha256sum. Adapter and protocol tests below still run on every host platform.
final _linuxInstallerSkip = Platform.isLinux
    ? false
    : 'Linux SSH installer integration runs in the Android Ubuntu CI job';

void main() {
  test('advertises Claude Code model and settings capabilities', () {
    final client = ClaudeCodeAgentClient(bridgeLoader: () async => 'bridge');
    addTearDown(client.close);

    expect(client.kind, AgentKind.claudeCode);
    expect(client.capabilities, AgentCapabilities.claudeCode);
    expect(client.capabilities.models, isTrue);
    expect(client.capabilities.globalSettings, isTrue);
    expect(client.capabilities.approvals, isTrue);
  });

  test('builds a quoted bridge command', () {
    expect(buildClaudeCodeBridgeCommand(''), managedClaudeCodeBridgeCommand);
    expect(
      buildClaudeCodeBridgeCommand(" /srv/team's app "),
      '$managedClaudeCodeBridgeCommand --directory '
      "'/srv/team'\"'\"'s app'",
    );
  });

  test('validates exact supported Claude Code 2.x versions', () {
    expect(ClaudeCodeBootstrap.validateVersion('2.1.293'), '2.1.293');
    expect(ClaudeCodeBootstrap.validateVersion('2.12.0'), '2.12.0');
    for (final version in [
      '',
      'latest',
      '2.0.9',
      '3.0.0',
      '2.1.3-rc.1',
      '2.01.3',
    ]) {
      expect(
        () => ClaudeCodeBootstrap.validateVersion(version),
        throwsArgumentError,
        reason: 'must reject $version',
      );
    }
  });

  test('pins launcher updates and skips a matching CLI install', () {
    final script = ClaudeCodeBootstrap.installScript(
      bridgeSource: 'bridge source',
      claudeVersion: '2.1.293',
    );
    expect(script, contains('version_matches_target'));
    expect(script, contains('跳过版本安装'));
    expect(
      ClaudeCodeBootstrap.launcherSource,
      contains('DISABLE_AUTOUPDATER=1'),
    );
    expect(
      ClaudeCodeBootstrap.launcherSource.indexOf('command -v claude'),
      lessThan(
        ClaudeCodeBootstrap.launcherSource.indexOf(r'$HOME/.local/bin/claude'),
      ),
    );
  });

  test(
    'non-login SSH discovery includes common per-user Claude and Node paths',
    () {
      expect(
        ClaudeCodeBootstrap.launcherSource,
        contains('.npm-global/bin/claude'),
      );
      expect(ClaudeCodeBootstrap.launcherSource, contains('.npm/bin/claude'));
      expect(
        ClaudeCodeBootstrap.launcherSource,
        contains('.nvm/versions/node/*/bin/claude'),
      );
      expect(
        ClaudeCodeBootstrap.launcherSource,
        contains('.nvm/versions/node/*/bin/node'),
      );
    },
  );

  test('parses a compatible remote Claude probe', () {
    const source = 'bridge source';
    final hash = ClaudeCodeBootstrap.bridgeSha256(source);
    final output =
        '''
__CODEX_REMOTE_OS=Linux
__CODEX_REMOTE_ARCH=x86_64
__CODEX_REMOTE_HOME=/home/dev
__CODEX_REMOTE_LIBC=glibc
__CODEX_REMOTE_HAS_SHELL=1
__CODEX_REMOTE_HAS_TAR=1
__CODEX_REMOTE_HAS_SHA256=1
__CODEX_REMOTE_HAS_FLOCK=1
__CODEX_REMOTE_HAS_SETSID_WAIT=1
__CODEX_REMOTE_DOWNLOADER=curl
__CODEX_REMOTE_CLAUDE_PATH=/usr/local/bin/claude
__CODEX_REMOTE_CLAUDE_VERSION=2.1.150
__CODEX_REMOTE_CLAUDE_NODE=/usr/bin/node
__CODEX_REMOTE_CLAUDE_BRIDGE=/home/dev/.local/bin/codex-remote-claude-bridge
__CODEX_REMOTE_CLAUDE_BRIDGE_SHA256=$hash
__CODEX_REMOTE_CLAUDE_LAUNCHER_SHA256=${ClaudeCodeBootstrap.bridgeSha256(ClaudeCodeBootstrap.launcherSource)}
''';

    final inspection = ClaudeCodeBootstrap.inspect(
      output,
      bridgeSource: source,
      claudeVersion: '2.1.150',
    );
    expect(inspection.detectedVersion, '2.1.150');
    expect(
      inspection.compatibleCommand,
      "'/home/dev/.local/bin/codex-remote-claude-bridge'",
    );
  });

  test('checks bridge prerequisites without requiring download tools', () {
    const host = '''
__CODEX_REMOTE_OS=Linux
__CODEX_REMOTE_ARCH=x86_64
__CODEX_REMOTE_HOME=/home/dev
__CODEX_REMOTE_HAS_SHELL=1
__CODEX_REMOTE_HAS_SHA256=1
__CODEX_REMOTE_HAS_FLOCK=1
__CODEX_REMOTE_HAS_SETSID_WAIT=1
''';
    const cli = '''
__CODEX_REMOTE_CLAUDE_PATH=/home/dev/.local/bin/claude
__CODEX_REMOTE_CLAUDE_VERSION=2.1.150 (Claude Code)
''';
    String? problem(String value) => ClaudeCodeBootstrap.inspect(
      value,
      bridgeSource: 'source',
      claudeVersion: '2.1.150',
    ).installationProblem;
    expect(problem(host), isNotNull);
    expect(problem('$host$cli'), isNotNull);
    expect(problem('$host${cli.replaceAll('2.1.150', '2.0.9')}'), isNotNull);
    expect(
      problem('$host${cli}__CODEX_REMOTE_CLAUDE_NODE=/usr/bin/node\n'),
      isNull,
    );
  });

  test(
    'first install is eligible with existing Node or supported managed Node',
    () {
      const bare = '''
__CODEX_REMOTE_OS=Linux
__CODEX_REMOTE_ARCH=x86_64
__CODEX_REMOTE_HOME=/home/dev
__CODEX_REMOTE_LIBC=glibc
__CODEX_REMOTE_HAS_SHELL=1
__CODEX_REMOTE_HAS_TAR=1
__CODEX_REMOTE_HAS_SHA256=1
__CODEX_REMOTE_HAS_FLOCK=1
__CODEX_REMOTE_HAS_SETSID_WAIT=1
__CODEX_REMOTE_DOWNLOADER=curl
__CODEX_REMOTE_CLAUDE_HAS_BASH=1
''';
      for (final node in ['', '__CODEX_REMOTE_CLAUDE_NODE=/usr/bin/node\n']) {
        final inspection = ClaudeCodeBootstrap.inspect(
          '$bare$node',
          bridgeSource: 'bridge',
        );
        expect(inspection.installationProblem, isNull);
        expect(inspection.compatibleCommand, isNull);
        expect(inspection.detectedVersion, isNull);
      }
      for (final missing in [
        bare.replaceFirst('DOWNLOADER=curl', 'DOWNLOADER=none'),
        bare.replaceFirst('HAS_BASH=1', 'HAS_BASH=0'),
        bare.replaceFirst('ARCH=x86_64', 'ARCH=i686'),
        bare.replaceFirst('HAS_FLOCK=1', 'HAS_FLOCK=0'),
        bare.replaceFirst('HAS_TAR=1', 'HAS_TAR=0'),
      ]) {
        expect(
          ClaudeCodeBootstrap.inspect(
            missing,
            bridgeSource: 'bridge',
          ).installationProblem,
          isNotNull,
          reason: missing,
        );
      }
    },
  );

  test(
    'a supported CLI at another pinned version requests setup, not failure',
    () {
      const source = 'bridge source';
      final hash = ClaudeCodeBootstrap.bridgeSha256(source);
      final output =
          '''
__CODEX_REMOTE_OS=Linux
__CODEX_REMOTE_HOME=/home/dev
__CODEX_REMOTE_HAS_SHELL=1
__CODEX_REMOTE_HAS_SHA256=1
__CODEX_REMOTE_HAS_FLOCK=1
__CODEX_REMOTE_HAS_SETSID_WAIT=1
__CODEX_REMOTE_CLAUDE_PATH=/home/dev/.local/bin/claude
__CODEX_REMOTE_CLAUDE_VERSION=2.1.150 (Claude Code)
__CODEX_REMOTE_CLAUDE_NODE=/usr/bin/node
__CODEX_REMOTE_CLAUDE_BRIDGE=/home/dev/.local/bin/codex-remote-claude-bridge
__CODEX_REMOTE_CLAUDE_BRIDGE_SHA256=$hash
__CODEX_REMOTE_CLAUDE_LAUNCHER_SHA256=${ClaudeCodeBootstrap.bridgeSha256(ClaudeCodeBootstrap.launcherSource)}
''';

      final inspection = ClaudeCodeBootstrap.inspect(
        output,
        bridgeSource: source,
        claudeVersion: '2.1.293',
      );
      expect(inspection.detectedVersion, '2.1.150 (Claude Code)');
      expect(inspection.compatibleCommand, isNull);
      expect(inspection.installationProblem, isNull);
    },
  );

  test(
    'handshake and thread RPCs stay isolated from Codex configuration',
    () async {
      final session = _Session();
      final host = _Host();
      String? command;
      final client = ClaudeCodeAgentClient(
        sessionOpener: (_, value) async {
          command = value;
          return session;
        },
      );
      addTearDown(client.close);
      await client.connect(
        const ServerProfile(id: 'test', workspace: "/srv/team's app"),
        host,
      );
      expect(
        command,
        "exec $managedClaudeCodeBridgeCommand --directory '/srv/team'\"'\"'s app'",
      );
      expect(command, isNot(contains('.codex')));
      final created = await client.startThread(cwd: '/workspace');
      expect(created.thread.id, 'claude-thread');
      final start = session.requests.firstWhere(
        (value) => value['method'] == 'thread/start',
      );
      expect(start['params'] as Map, isNot(contains('config')));
      expect(
        await client.startTurn(threadId: created.thread.id, text: 'hello'),
        'claude-turn',
      );
      final resumed = await client.resumeThread(created.thread.id);
      expect(resumed.thread.id, created.thread.id);
      expect(resumed.timeline, hasLength(1));
      expect(resumed.timeline.single.text, 'Claude reply');
      expect(host.commands, isEmpty);
    },
  );

  test('runtime progress uses only protocol progress lines', () async {
    final host = _Host();
    final client = ClaudeCodeAgentClient(
      bridgeLoader: () async => 'process.exit(0);',
    );
    addTearDown(client.close);
    final progress = <RemoteInstallProgress>[];
    const profile = ServerProfile(
      id: 'test',
      claudeCodeVersion: '2.1.280',
      proxyUrl: 'http://127.0.0.1:7890',
    );
    await client.installRuntime(profile, host, onProgress: progress.add);
    expect(host.scripts, hasLength(1));
    expect(host.scripts.single, contains("TARGET_VERSION='2.1.280'"));
    expect(
      host.scripts.single,
      contains("CLAUDE_PROXY='http://127.0.0.1:7890'"),
    );
    expect(progress.map((value) => value.percent), [5, 25, 100]);
    expect(
      progress.any((value) => value.message.contains('diagnostic')),
      isFalse,
    );
  });

  test(
    'rejects unsupported local hosts before opening a Codex session',
    () async {
      var opened = false;
      final client = ClaudeCodeAgentClient(
        sessionOpener: (_, _) async {
          opened = true;
          return _Session();
        },
      );
      addTearDown(client.close);
      expect(
        () => client.connect(const ServerProfile(id: 'local'), _LocalHost()),
        throwsUnsupportedError,
      );
      expect(opened, isFalse);
    },
  );

  test(
    'missing CI Node reports the prerequisite before creating a fixture',
    () async {
      final emptyPath = await Directory.systemTemp.createTemp('no-node-');
      addTearDown(() => emptyPath.delete(recursive: true));
      await expectLater(
        _requireNodeExecutable(path: emptyPath.path),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('Node.js is required'),
          ),
        ),
      );
    },
    skip: _linuxInstallerSkip,
  );

  test(
    'fresh install runs the requested native version and makes the bridge connectable',
    () async {
      final fixture = await _RuntimeFixture.create(withCli: false);
      addTearDown(fixture.close);
      final path = await fixture.firstInstallTools();
      const source = 'console.log("fresh-install-ok");';
      const version = '2.1.280';
      const proxy = 'http://127.0.0.1:18880';
      Future<AgentRuntimeInspection> probe() async {
        final result = await fixture.script(
          ClaudeCodeBootstrap.combinedProbeScript,
          path: path,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return ClaudeCodeBootstrap.inspect(
          result.stdout as String,
          bridgeSource: source,
          claudeVersion: version,
        );
      }

      final before = await probe();
      expect(before.compatibleCommand, isNull);
      expect(before.installationProblem, isNull);
      expect(
        await File('${fixture.directory.path}/installer-ran').exists(),
        isFalse,
      );
      final install = await fixture.scriptFromStdin(
        ClaudeCodeBootstrap.installScript(
          bridgeSource: source,
          claudeVersion: version,
          proxyUrl: proxy,
        ),
        path: path,
      );
      expect(install.exitCode, 0, reason: '${install.stderr}');
      expect(
        await File('${fixture.directory.path}/download-args').readAsString(),
        contains('https://claude.ai/install.sh'),
      );
      expect(
        await File('${fixture.directory.path}/download-proxy').readAsString(),
        proxy,
      );
      expect(
        await File('${fixture.directory.path}/installer-ran').readAsString(),
        version,
      );
      final after = await probe();
      expect(after.compatibleCommand, isNotNull);
      expect(after.detectedVersion, startsWith(version));
      final launch = await fixture.script(
        'exec ~/.local/bin/codex-remote-claude-bridge',
        path: path,
      );
      expect(launch.exitCode, 0, reason: '${launch.stderr}');
      expect(launch.stdout, 'fresh-install-ok\n');
      expect(
        await File(
          '${fixture.directory.path}/.claude/settings.json',
        ).readAsString(),
        '{"user":"retained"}',
      );
    },
    skip: _linuxInstallerSkip,
  );

  test(
    'a partial native download is never executed and a subsequent retry succeeds',
    () async {
      final fixture = await _RuntimeFixture.create(withCli: false);
      addTearDown(fixture.close);
      final path = await fixture.firstInstallTools();
      final fail = File('${fixture.directory.path}/fixture-download-failure');
      await fail.create();
      final script = ClaudeCodeBootstrap.installScript(
        bridgeSource: 'console.log("retry-ok");',
        claudeVersion: '2.1.280',
      );
      final result = await fixture.scriptFromStdin(script, path: path);
      expect(result.exitCode, isNot(0));
      expect(
        await File('${fixture.directory.path}/installer-ran').exists(),
        isFalse,
      );
      expect(
        await File(
          '${fixture.directory.path}/.local/bin/codex-remote-claude-bridge',
        ).exists(),
        isFalse,
      );
      await fail.delete();
      final retry = await fixture.scriptFromStdin(script, path: path);
      expect(retry.exitCode, 0, reason: '${retry.stderr}');
    },
    skip: _linuxInstallerSkip,
  );

  test(
    'blank host prepares real pinned Node and installs Claude and the bridge offline',
    () async {
      // Optional integration using the official archive already in the CI
      // mirror/local artifact cache. Never download a dependency for a test,
      // bypass sha256sum, or change the hash embedded in the production script.
      final archResult = await Process.run('uname', ['-m']);
      final arch = switch ((archResult.stdout as String).trim()) {
        'x86_64' => 'x64',
        'aarch64' => 'arm64',
        _ => null,
      };
      if (arch == null) {
        markTestSkipped('No pinned archive for this host architecture');
        return;
      }
      final archive = File(
        Platform.environment['CLAUDE_TEST_NODE_ARCHIVE'] ??
            '../.workflow-cache/hosted-downloads/node-v$pinnedNodeVersion-linux-$arch.tar.gz',
      );
      if (!await archive.exists()) {
        markTestSkipped(
          'Pinned offline Node archive unavailable; set CLAUDE_TEST_NODE_ARCHIVE to enable',
        );
        return;
      }
      final fixture = await _RuntimeFixture.create(withCli: false);
      addTearDown(fixture.close);
      final path = await fixture.firstInstallTools();
      await Link('${fixture.directory.path}/.local/bin/node').delete();
      await Link(
        '${fixture.directory.path}/fixture-node.tgz',
      ).create(archive.absolute.path);
      const bridge = 'console.log(process.version);';
      const version = '2.1.280';
      final result = await fixture.scriptFromStdin(
        ClaudeCodeBootstrap.installScript(
          bridgeSource: bridge,
          claudeVersion: version,
        ),
        path: path,
        isolate: true,
      );
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      final probe = await fixture.script(
        ClaudeCodeBootstrap.combinedProbeScript,
        path: path,
      );
      final inspected = ClaudeCodeBootstrap.inspect(
        probe.stdout as String,
        bridgeSource: bridge,
        claudeVersion: version,
      );
      expect(inspected.compatibleCommand, isNotNull);
      expect(inspected.detectedVersion, startsWith(version));
      final launched = await fixture.script(
        'exec ~/.local/bin/codex-remote-claude-bridge',
        path: path,
      );
      expect(launched.exitCode, 0, reason: '${launched.stderr}');
      expect(launched.stdout, 'v$pinnedNodeVersion\n');
      expect(
        await File(
          '${fixture.directory.path}/.local/bin/codex-remote',
        ).exists(),
        isFalse,
      );
    },
    timeout: const Timeout(Duration(seconds: 40)),
    skip: _linuxInstallerSkip,
  );

  test(
    'no Node: corrupt shared-runtime download fails before any Claude install',
    () async {
      final fixture = await _RuntimeFixture.create(withCli: false);
      addTearDown(fixture.close);
      final path = await fixture.firstInstallTools();
      await Link('${fixture.directory.path}/.local/bin/node').delete();
      final script = ClaudeCodeBootstrap.installScript(
        bridgeSource: 'console.log("invalid-runtime");',
      );
      // Use a private process group for the shared runtime watchdog just as a
      // production SSH install does. The stub returns corrupt local bytes for
      // the official Node archive; no outside download is allowed in this test.
      final result = await fixture.scriptFromStdin(
        script,
        path: path,
        isolate: true,
      );
      expect(result.exitCode, isNot(0));
      expect(
        await File('${fixture.directory.path}/download-args').readAsString(),
        contains('https://nodejs.org/dist/'),
      );
      expect(
        await File('${fixture.directory.path}/installer-ran').exists(),
        isFalse,
      );
      expect(
        await File(
          '${fixture.directory.path}/.local/bin/codex-remote-claude-bridge',
        ).exists(),
        isFalse,
      );
    },
    skip: _linuxInstallerSkip,
  );

  test(
    'fresh installer returning the wrong CLI version does not replace bridge or login',
    () async {
      final fixture = await _RuntimeFixture.create(withCli: false);
      addTearDown(fixture.close);
      final path = await fixture.firstInstallTools();
      final bridge = File(
        '${fixture.directory.path}/.local/share/codex-remote/claude/bridge.cjs',
      );
      await bridge.parent.create(recursive: true);
      await bridge.writeAsString('old bridge');
      await File('${fixture.directory.path}/fixture-wrong-version').create();
      final result = await fixture.scriptFromStdin(
        ClaudeCodeBootstrap.installScript(
          bridgeSource: 'console.log("should not replace");',
          claudeVersion: '2.1.280',
        ),
        path: path,
      );
      expect(result.exitCode, isNot(0));
      expect(await bridge.readAsString(), 'old bridge');
      expect(
        await File(
          '${fixture.directory.path}/.claude/settings.json',
        ).readAsString(),
        '{"user":"retained"}',
      );
    },
    skip: _linuxInstallerSkip,
  );

  test(
    'uses managed Node when the SSH PATH has no Node executable',
    () async {
      final fixture = await _RuntimeFixture.create();
      addTearDown(fixture.close);
      final tools = Directory('${fixture.directory.path}/tools');
      await tools.create();
      for (final command in [
        'cat',
        'dirname',
        'mkdir',
        'flock',
        'mktemp',
        'sha256sum',
        'cut',
        'chmod',
        'sh',
        'mv',
        'rm',
        'rmdir',
      ]) {
        await Link('${tools.path}/$command').create('/usr/bin/$command');
      }
      final managed = File(
        '${fixture.directory.path}/.local/share/codex-remote/runtime/node-test/bin/node',
      );
      await managed.parent.create(recursive: true);
      await Link(managed.path).create(fixture.nodeExecutable);
      final result = await fixture.script(
        ClaudeCodeBootstrap.installScript(
          bridgeSource: 'console.log("managed-node-ok");',
        ),
        path: tools.path,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final launched = await fixture.script(
        'exec ~/.local/bin/codex-remote-claude-bridge',
        path: tools.path,
      );
      expect(launched.exitCode, 0, reason: '${launched.stderr}');
      expect(launched.stdout, 'managed-node-ok\n');
    },
    skip: _linuxInstallerSkip,
  );

  test(
    'installs, executes, detects tampering and preserves user data on uninstall',
    () async {
      final fixture = await _RuntimeFixture.create();
      addTearDown(fixture.close);
      const source =
          'console.log(JSON.stringify({args:process.argv.slice(2),cli:process.env.CLAUDE_BIN,codex:process.env.CODEX_ONLY_SENTINEL??null}));\n';
      var result = await fixture.script(
        ClaudeCodeBootstrap.installScript(bridgeSource: source),
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final client = ClaudeCodeAgentClient();
      addTearDown(client.close);
      result = await fixture.script(
        client.buildSessionCommand(
          const ServerProfile(
            id: 'test',
            remoteCommand:
                "~/.local/bin/codex-remote-claude-bridge --directory '/workspace with spaces'",
          ),
        ),
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final output = jsonDecode(result.stdout as String) as Map;
      expect(output['args'], ['--directory', '/workspace with spaces']);
      expect(output['cli'], '${fixture.directory.path}/.local/bin/claude');
      expect(output['codex'], isNull);
      result = await fixture.script(ClaudeCodeBootstrap.combinedProbeScript);
      expect(
        ClaudeCodeBootstrap.inspect(
          result.stdout as String,
          bridgeSource: source,
        ).compatibleCommand,
        isNotNull,
      );
      final installed = File(
        '${fixture.directory.path}/.local/share/codex-remote/claude/bridge.cjs',
      );
      await installed.writeAsString('console.log("corrupt");');
      result = await fixture.script(ClaudeCodeBootstrap.combinedProbeScript);
      expect(
        ClaudeCodeBootstrap.inspect(
          result.stdout as String,
          bridgeSource: source,
        ).compatibleCommand,
        isNull,
      );
      result = await fixture.script(
        ClaudeCodeBootstrap.installScript(bridgeSource: source),
      );
      expect(result.exitCode, 0);
      final launcher = File(
        '${fixture.directory.path}/.local/bin/codex-remote-claude-bridge',
      );
      await launcher.writeAsString('\n# changed\n', mode: FileMode.append);
      result = await fixture.script(ClaudeCodeBootstrap.combinedProbeScript);
      expect(
        ClaudeCodeBootstrap.inspect(
          result.stdout as String,
          bridgeSource: source,
        ).compatibleCommand,
        isNull,
      );
      final history = File('${installed.parent.path}/threads.json');
      await history.writeAsString('{"kept":true}');
      result = await fixture.script(ClaudeCodeBootstrap.uninstallScript);
      expect(result.exitCode, 0);
      expect(await launcher.exists(), isFalse);
      expect(await installed.exists(), isFalse);
      expect(await history.readAsString(), '{"kept":true}');
      expect(
        await File(
          '${fixture.directory.path}/.claude/settings.json',
        ).readAsString(),
        '{"user":"retained"}',
      );
      expect(
        await File('${fixture.directory.path}/.local/bin/claude').exists(),
        isTrue,
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
    skip: _linuxInstallerSkip,
  );

  test(
    'upgrades an old CLI and rejects invalid source before replacing bridge',
    () async {
      final fixture = await _RuntimeFixture.create();
      addTearDown(fixture.close);
      const source = 'console.log("valid");';
      expect(
        (await fixture.script(
          ClaudeCodeBootstrap.installScript(bridgeSource: source),
        )).exitCode,
        0,
      );
      final badSyntax = await fixture.script(
        ClaudeCodeBootstrap.installScript(
          bridgeSource: 'not valid javascript !!',
        ),
      );
      expect(badSyntax.exitCode, isNot(0));
      final installed = File(
        '${fixture.directory.path}/.local/share/codex-remote/claude/bridge.cjs',
      );
      expect(await installed.readAsString(), source);
      await fixture.writeCli('2.0.9');
      final oldVersion = await fixture.script(
        ClaudeCodeBootstrap.installScript(
          bridgeSource: 'console.log("replacement");',
        ),
      );
      expect(oldVersion.exitCode, 0, reason: '${oldVersion.stderr}');
      expect(await installed.readAsString(), 'console.log("replacement");');
    },
    timeout: const Timeout(Duration(seconds: 30)),
    skip: _linuxInstallerSkip,
  );

  test(
    'skips native and npm version installation when the CLI already matches',
    () async {
      final fixture = await _RuntimeFixture.create();
      addTearDown(fixture.close);
      await fixture.writeCli('2.1.293', supportsInstall: false);
      await fixture.writeNpm(installedVersion: '2.1.279');
      final result = await fixture.script(
        ClaudeCodeBootstrap.installScript(
          bridgeSource: 'console.log("matching");',
          claudeVersion: '2.1.293',
        ),
      );
      expect(result.exitCode, 0, reason: 'matching target should skip install');
      expect(result.stdout, contains('跳过版本安装'));
      expect(
        await File('${fixture.directory.path}/native-install-called').exists(),
        isFalse,
      );
      expect(
        await File('${fixture.directory.path}/npm-args').exists(),
        isFalse,
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
    skip: _linuxInstallerSkip,
  );

  test(
    'prefers the active PATH CLI over a stale home installation',
    () async {
      final fixture = await _RuntimeFixture.create();
      addTearDown(fixture.close);
      final active = File('${fixture.directory.path}/active/bin/claude');
      await active.parent.create(recursive: true);
      await active.writeAsString(
        '#!/bin/sh\nprintf "%s\\n" "2.1.293 (Claude Code)"\n',
      );
      await Process.run('chmod', ['700', active.path]);
      final path =
          '${active.parent.path}:${fixture.directory.path}/.local/bin:/usr/bin:/bin';
      final result = await fixture.script(
        ClaudeCodeBootstrap.installScript(
          bridgeSource: 'console.log(process.env.CLAUDE_BIN);',
          claudeVersion: '2.1.293',
        ),
        path: path,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final launch = await fixture.script(
        'exec ~/.local/bin/codex-remote-claude-bridge',
        path: path,
      );
      expect((launch.stdout as String).trim(), active.path);
      expect(
        await File(
          '${fixture.directory.path}/.local/share/fixture-claude-version',
        ).readAsString(),
        '2.1.150',
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
    skip: _linuxInstallerSkip,
  );

  test(
    'switches to an exact older version without changing login configuration',
    () async {
      final fixture = await _RuntimeFixture.create();
      addTearDown(fixture.close);
      await fixture.writeCli('2.1.293');
      final result = await fixture.script(
        ClaudeCodeBootstrap.installScript(
          bridgeSource: 'console.log("older");',
          claudeVersion: '2.1.150',
        ),
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final probe = await fixture.script(
        ClaudeCodeBootstrap.combinedProbeScript,
      );
      final inspection = ClaudeCodeBootstrap.inspect(
        probe.stdout as String,
        bridgeSource: 'console.log("older");',
        claudeVersion: '2.1.150',
      );
      expect(inspection.compatibleCommand, isNotNull);
      expect(inspection.detectedVersion, '2.1.150 (Claude Code)');
      expect(
        await File(
          '${fixture.directory.path}/.claude/settings.json',
        ).readAsString(),
        '{"user":"retained"}',
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
    skip: _linuxInstallerSkip,
  );

  test(
    'updates the current npm package without native migration and rejects a mismatched result',
    () async {
      final fixture = await _RuntimeFixture.create();
      addTearDown(fixture.close);
      await fixture.writeCli('2.1.150', npmManaged: true);
      await fixture.writeNpm();
      const source = 'console.log("retained bridge");';
      final result = await fixture.script(
        ClaudeCodeBootstrap.installScript(
          bridgeSource: source,
          claudeVersion: '2.1.280',
        ),
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(
        await File('${fixture.directory.path}/npm-args').readAsString(),
        contains('@anthropic-ai/claude-code@2.1.280'),
      );
      expect(
        await File('${fixture.directory.path}/native-install-called').exists(),
        isFalse,
      );
      final installed = File(
        '${fixture.directory.path}/.local/share/codex-remote/claude/bridge.cjs',
      );
      expect(await installed.readAsString(), source);
      await fixture.writeNpm(installedVersion: '2.1.279');
      final mismatch = await fixture.script(
        ClaudeCodeBootstrap.installScript(
          bridgeSource: 'console.log("must not replace");',
          claudeVersion: '2.1.293',
        ),
      );
      expect(mismatch.exitCode, 65);
      expect(mismatch.stderr, contains('版本与目标版本不一致'));
      expect(await installed.readAsString(), source);
      expect(
        await File(
          '${fixture.directory.path}/.claude/settings.json',
        ).readAsString(),
        '{"user":"retained"}',
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
    skip: _linuxInstallerSkip,
  );

  test(
    'title uses a separate RPC with the selected model and no chat turn',
    () async {
      final session = _Session();
      final client = ClaudeCodeAgentClient(
        sessionOpener: (_, _) async => session,
      );
      addTearDown(client.close);
      const profile = ServerProfile(id: 'server');
      final host = _Host();
      await client.connect(profile, host);
      final title = await client.generateThreadTitle(
        profile,
        text: '优化附件队列',
        model: 'selected-claude',
      );
      expect(title, '附件队列优化');
      final request = session.requests.singleWhere(
        (r) => r['method'] == 'agent/title/generate',
      );
      expect((request['params'] as Map)['model'], 'selected-claude');
      expect((request['params'] as Map)['prompt'], contains('优化附件队列'));
      expect(
        session.requests.where(
          (r) => r['method'] == 'turn/start' || r['method'] == 'thread/start',
        ),
        isEmpty,
      );
      expect(host.commands, isEmpty);
      expect(host.scripts, isEmpty);
    },
  );

  test('settings use Claude extension RPCs and preserve blank keys', () async {
    final session = _Session();
    final client = ClaudeCodeAgentClient(
      sessionOpener: (_, _) async => session,
    );
    addTearDown(client.close);
    const profile = ServerProfile(id: 'server');
    final host = _Host();
    await client.connect(profile, host);
    final settings = await client.readGlobalSettings(profile);
    expect(settings.modelProvider, 'anthropic');
    expect(settings.model, 'm-claude');
    expect(settings.apiKey, 'fixture-token');
    expect(settings.hasStoredAuthentication, true);
    await client.writeGlobalSettings(
      profile,
      baseUrl: 'https://example.invalid',
      apiKey: '',
      proxyUrl: '',
      defaultModel: 'claude-opus-5-5',
      defaultSubagentModel: 'claude-haiku-4-5',
      defaultReasoningEffort: 'xhigh',
      contextLimit: 0,
      preserveCurrentProvider: true,
    );
    final write = session.requests.singleWhere(
      (request) => request['method'] == 'agent/settings/write',
    );
    // The sub-agent default always travels with the write, blank included: a
    // stale server value would otherwise keep pinning delegated work.
    expect(write['params'], {
      'baseUrl': 'https://example.invalid',
      'apiKey': '',
      'proxyUrl': '',
      'defaultModel': 'claude-opus-5-5',
      'defaultSubagentModel': 'claude-haiku-4-5',
      'defaultReasoningEffort': 'xhigh',
      'contextLimit': 0,
    });
    final result = await client.testGlobalSettings(
      profile,
      baseUrl: 'https://draft.invalid',
      apiKey: 'draft-token',
      proxyUrl: '',
      testModel: 'claude-opus-5-5',
    );
    expect(result.successful, true);
    final test = session.requests.singleWhere(
      (request) => request['method'] == 'agent/settings/test',
    );
    expect((test['params'] as Map)['apiKey'], 'draft-token');
    final models = await client.fetchApiModels(
      profile,
      baseUrl: '',
      apiKey: '',
      proxyUrl: '',
    );
    expect(models, hasLength(2));
    expect(models.first.modelId, 'claude-opus-5-5');
    expect(models.first.contextWindowTokens, 1000000);
    expect(models.last.contextWindowTokens, 0);
    expect(host.commands, isEmpty);
    expect(host.scripts, isEmpty);
  });

  test(
    'installed bridge bundles settings with a single hash and no relative require dependency',
    () async {
      final source = await ClaudeCodeBridgeAsset.load(bundle: _BridgeAssets());
      expect(source, startsWith('#!/usr/bin/env node\n'));
      expect(RegExp(r'^#!', multiLine: true).allMatches(source), hasLength(1));
      final fixture = await _RuntimeFixture.create();
      addTearDown(fixture.close);
      final result = await fixture.script(
        ClaudeCodeBootstrap.installScript(bridgeSource: source),
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final launched = await fixture.script(
        'exec ~/.local/bin/codex-remote-claude-bridge',
      );
      expect(launched.exitCode, 0, reason: '${launched.stderr}');
      expect(launched.stdout, 'settings-ready\n');
    },
    skip: _linuxInstallerSkip,
  );

  test(
    'installs large bridge sources without putting base64 content in argv',
    () async {
      final fixture = await _RuntimeFixture.create();
      addTearDown(fixture.close);
      final source =
          'console.log("large");\n${List.filled(300000, 'x').join()}';
      final script = ClaudeCodeBootstrap.installScript(bridgeSource: source);
      expect(script, contains('process.stdin.on("data"'));
      expect(script, isNot(contains('process.argv[2]')));
      expect(script.length, greaterThan(131072));
      final result = await fixture.scriptFromStdin(script);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(
        await File(
          '${fixture.directory.path}/.local/share/codex-remote/claude/bridge.cjs',
        ).readAsString(),
        source,
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
    skip: _linuxInstallerSkip,
  );
}

Future<String> _requireNodeExecutable({String? path}) async {
  final result = await Process.run('/bin/sh', [
    '-c',
    'command -v node',
  ], environment: path == null ? null : {'PATH': path});
  final executable = (result.stdout as String).trim();
  if (result.exitCode != 0 || executable.isEmpty) {
    throw StateError(
      'Node.js is required for Linux installer integration tests. '
      'Prepare the CI Node runtime and export its bin directory in PATH.',
    );
  }
  return executable;
}

class _RuntimeFixture {
  _RuntimeFixture(this.directory, this.nodeExecutable);
  final Directory directory;
  final String nodeExecutable;

  static Future<_RuntimeFixture> create({bool withCli = true}) async {
    final nodeExecutable = await _requireNodeExecutable();
    final fixture = _RuntimeFixture(
      await Directory.systemTemp.createTemp('claude bootstrap '),
      nodeExecutable,
    );
    await Directory(
      '${fixture.directory.path}/.local/bin',
    ).create(recursive: true);
    await Directory(
      '${fixture.directory.path}/.local/share',
    ).create(recursive: true);
    await Link(
      '${fixture.directory.path}/.local/bin/node',
    ).create(nodeExecutable);
    await Directory('${fixture.directory.path}/.claude').create();
    await Directory('${fixture.directory.path}/.codex').create();
    await File(
      '${fixture.directory.path}/.claude/settings.json',
    ).writeAsString('{"user":"retained"}');
    await File(
      '${fixture.directory.path}/.codex/codex-remote.env',
    ).writeAsString('export CODEX_ONLY_SENTINEL=wrong\n');
    if (withCli) await fixture.writeCli('2.1.150');
    return fixture;
  }

  // Hermetic SSH PATH: no host Claude, npm, downloader or profile lookup.
  // The fake curl can write a runnable artifact and still exit unsuccessfully,
  // just like a transfer interrupted after its first chunk.
  Future<String> firstInstallTools() async {
    final tools = Directory('${directory.path}/tools');
    await tools.create();
    for (final tool in [
      'bash',
      'sh',
      'cat',
      'cut',
      'dirname',
      'mkdir',
      'flock',
      'mktemp',
      'sha256sum',
      'chmod',
      'mv',
      'rm',
      'rmdir',
      'readlink',
      'setsid',
      'true',
      'tar',
      'uname',
      'cp',
      'ldd',
      'getconf',
      'awk',
      'date',
      'df',
      'sleep',
      'tr',
      'wc',
      'grep',
      'gzip',
      'env',
    ]) {
      await Link('${tools.path}/$tool').create('/usr/bin/$tool');
    }
    final installer = File('${directory.path}/native-installer.sh');
    await installer.writeAsString(r'''set -eu
printf '%s' "$1" > "$HOME/installer-ran"
VERSION="$1"
if [ -e "$HOME/fixture-wrong-version" ]; then VERSION='2.1.100'; fi
printf '#!/bin/sh\necho "%s (Claude Code)"\n' "$VERSION" > "$HOME/.local/bin/claude"
chmod 700 "$HOME/.local/bin/claude"
''');
    final curl = File('${tools.path}/curl');
    await curl.writeAsString(r'''#!/bin/sh
set -eu
printf '%s\n' "$@" > "$HOME/download-args"
printf '%s' "${HTTPS_PROXY:-}" > "$HOME/download-proxy"
url= output=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o|--output) shift; output="$1";;
    https://*) url="$1";;
  esac
  shift
done
case "$url" in
  https://nodejs.org/dist/*)
    if [ -f "$HOME/fixture-node.tgz" ]; then cp "$HOME/fixture-node.tgz" "$output";
    else printf 'corrupt fixture' > "$output"; fi
    exit 0 ;;
  https://claude.ai/install.sh) ;;
  *) exit 101 ;;
esac
if [ -n "$output" ]; then cp "$HOME/native-installer.sh" "$output"
else cat "$HOME/native-installer.sh"; fi
[ ! -e "$HOME/fixture-download-failure" ] || exit 18
''');
    await Process.run('chmod', ['700', curl.path]);
    return '${directory.path}/.local/bin:${tools.path}';
  }

  Future<void> writeCli(
    String version, {
    bool supportsInstall = true,
    bool npmManaged = false,
  }) async {
    final cli = File(
      npmManaged
          ? '${directory.path}/.local/lib/node_modules/@anthropic-ai/claude-code/cli.js'
          : '${directory.path}/.local/bin/claude',
    );
    await cli.parent.create(recursive: true);
    await File(
      '${directory.path}/.local/share/fixture-claude-version',
    ).writeAsString(version);
    await cli.writeAsString('''#!/bin/sh
STATE="\$HOME/.local/share/fixture-claude-version"
if [ "\$1" = install ]; then
  printf '%s' called > "\$HOME/native-install-called"
  ${supportsInstall ? '' : 'exit 1'}
  mkdir -p "\$(dirname "\$STATE")"
  printf '%s' "\$2" > "\$STATE"
  exit 0
fi
VERSION="\$(cat "\$STATE" 2>/dev/null || printf '%s' '$version')"
printf '%s\\n' "\$VERSION (Claude Code)"
''');
    await Process.run('chmod', ['700', cli.path]);
    if (npmManaged) {
      final command = Link('${directory.path}/.local/bin/claude');
      if (await File(command.path).exists()) await File(command.path).delete();
      await command.create(cli.path);
    }
  }

  Future<void> writeNpm({String? installedVersion}) async {
    final npm = File('${directory.path}/.local/bin/npm');
    final packageVersion = installedVersion ?? r'${PACKAGE##*@}';
    await npm.writeAsString('''#!/bin/sh
if [ "\$1" = root ] && [ "\$2" = --global ]; then
  printf '%s\\n' "\$HOME/.local/lib/node_modules"
  exit 0
fi
if [ "\$1" = prefix ] && [ "\$2" = --global ]; then
  printf '%s\\n' "\$HOME/.local"
  exit 0
fi
printf '%s\\n' "\$*" > "\$HOME/npm-args"
for ARG in "\$@"; do PACKAGE="\$ARG"; done
VERSION="$packageVersion"
printf '%s' "\$VERSION" > "\$HOME/.local/share/fixture-claude-version"
''');
    await Process.run('chmod', ['700', npm.path]);
  }

  Future<ProcessResult> script(String source, {String? path}) async =>
      Process.run(
        '/bin/sh',
        ['-c', source],
        environment: {
          'HOME': directory.path,
          'PATH': path ?? '${directory.path}/.local/bin:/usr/bin:/bin',
        },
        includeParentEnvironment: false,
      );

  Future<ProcessResult> scriptFromStdin(
    String source, {
    String? path,
    bool isolate = false,
  }) async {
    final process = await Process.start(
      isolate ? '/usr/bin/setsid' : '/bin/sh',
      [
        if (isolate) ...['--wait', '/bin/sh'],
        '-s',
      ],
      environment: {
        'HOME': directory.path,
        'PATH': path ?? '${directory.path}/.local/bin:/usr/bin:/bin',
      },
      includeParentEnvironment: false,
    );
    final stdout = process.stdout.transform(utf8.decoder).join();
    final stderr = process.stderr.transform(utf8.decoder).join();
    process.stdin.write(source);
    await process.stdin.close();
    final exitCode = await process.exitCode;
    return ProcessResult(process.pid, exitCode, await stdout, await stderr);
  }

  Future<void> close() => directory.delete(recursive: true);
}

class _Host
    implements
        RemoteServerClient,
        RemoteServerScriptClient,
        RemoteServerStreamingScriptClient {
  final commands = <String>[];
  final scripts = <String>[];
  @override
  bool get isConnected => true;
  @override
  Future<void> get done => Completer<void>().future;
  @override
  Future<String> run(
    String command, {
    Duration timeout = const Duration(seconds: 15),
    int maxOutputBytes = 1024 * 1024,
  }) async {
    commands.add(command);
    return '';
  }

  @override
  Future<String> runShellScript(
    String script, {
    Duration timeout = const Duration(seconds: 15),
    int maxOutputBytes = 1024 * 1024,
  }) async {
    scripts.add(script);
    return '';
  }

  @override
  Future<String> runStreamingShellScript(
    String script, {
    String command = 'sh -s',
    Duration timeout = const Duration(minutes: 30),
    int maxOutputBytes = 8 * 1024 * 1024,
    void Function(String)? onStdoutLine,
    void Function(String)? onStderrLine,
    RemoteExitErrorFormatter? formatExitError,
  }) async {
    scripts.add(script);
    onStdoutLine?.call('diagnostic, not completion');
    onStdoutLine?.call('::progress::25||校验连接组件|CLI 已就绪');
    return '';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Session implements CodexSession {
  final requests = <Map<String, dynamic>>[];
  final _stdout = StreamController<Uint8List>();
  final _stderr = StreamController<Uint8List>();
  final _done = Completer<void>();
  @override
  Stream<Uint8List> get stdout => _stdout.stream;
  @override
  Stream<Uint8List> get stderr => _stderr.stream;
  @override
  Future<void> get done => _done.future;
  @override
  void write(Uint8List data) {
    final request = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
    requests.add(request);
    if (request['id'] == null) return;
    final result = switch (request['method']) {
      'thread/start' => {
        'thread': {'id': 'claude-thread', 'cwd': '/workspace'},
      },
      'turn/start' => {
        'turn': {'id': 'claude-turn'},
      },
      'agent/settings/read' => {
        'model': 'm-claude',
        'reasoningEffort': 'high',
        'modelProvider': 'anthropic',
        'apiKey': 'fixture-token',
        'hasStoredAuthentication': true,
      },
      'agent/settings/test' => {'successful': true, 'message': 'API 连接成功'},
      'agent/title/generate' => {'title': '标题：“附件队列优化”'},
      'agent/models/list' => [
        {
          'modelId': 'claude-opus-5-5',
          'displayName': 'Opus 5.5',
          'contextWindowTokens': 1000000,
        },
        {'modelId': 'claude-opus-5-5'},
        {'modelId': 'custom', 'contextWindowTokens': -1},
        {'modelId': ''},
      ],
      'thread/resume' => {
        'thread': {
          'id': 'claude-thread',
          'cwd': '/workspace',
          'turns': [
            {
              'id': 'claude-turn',
              'status': 'completed',
              'items': [
                {'id': 'reply', 'type': 'agentMessage', 'text': 'Claude reply'},
              ],
            },
          ],
        },
      },
      _ => <String, Object?>{},
    };
    _stdout.add(
      Uint8List.fromList(
        utf8.encode('${jsonEncode({'id': request['id'], 'result': result})}\n'),
      ),
    );
  }

  @override
  void terminate() {
    if (!_done.isCompleted) _done.complete();
    unawaited(_stdout.close());
    unawaited(_stderr.close());
  }
}

class _LocalHost extends _Host implements LocalRemoteServerClient {}

class _BridgeAssets extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async {
    final source = key == claudeCodeSettingsAssetPath
        ? 'globalThis.__claudeRemoteSettings = {readSettings: () => "settings-ready"};'
        : '#!/usr/bin/env node\nconsole.log(globalThis.__claudeRemoteSettings.readSettings());';
    return ByteData.sublistView(Uint8List.fromList(utf8.encode(source)));
  }
}
