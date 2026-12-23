import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:codex_remote/src/agent/remote_version_catalog.dart';
import 'package:codex_remote/src/domain/models.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:flutter_test/flutter_test.dart';

class _Host implements RemoteServerScriptClient {
  _Host(this.run);

  final Future<String> Function(String script) run;
  int calls = 0;

  @override
  Future<String> runShellScript(
    String script, {
    Duration timeout = const Duration(seconds: 15),
    int maxOutputBytes = 1024 * 1024,
  }) {
    calls++;
    expect(timeout, greaterThan(const Duration(seconds: 28)));
    expect(maxOutputBytes, lessThanOrEqualTo(64 * 1024));
    return run(script);
  }
}

// Run the same sh script sent on stdin over SSH. Only curl is substituted.
// This checks the actual downloader environment, not just the template.
Future<_Host> _shell({
  required String package,
  String proxy = '',
  bool python = false,
  String response =
      '{"versions":{"0.170.0":{},"0.222.0-beta":{}},"dist-tags":{"latest":"0.200.1"}}',
  String status = '200 000',
  int exit = 0,
}) async {
  final dir = await Directory.systemTemp.createTemp('agent-versions-');
  addTearDown(() => dir.delete(recursive: true));
  for (final exe in ['mktemp', 'rm', python ? 'python3' : 'node']) {
    final path = await Process.run('sh', ['-c', 'command -v $exe']);
    expect(path.exitCode, 0);
    await Link('${dir.path}/$exe').create((path.stdout as String).trim());
  }
  final curl = File('${dir.path}/curl');
  await curl.writeAsString(r'''#!/bin/sh
set -eu
[ "$1" = --disable ] || exit 81
[ "${https_proxy-}" = "$EXPECTED_PROXY" ] || exit 82
[ -z "${HTTPS_PROXY-}${HTTP_PROXY-}${ALL_PROXY-}${http_proxy-}${all_proxy-}${NO_PROXY-}${no_proxy-}" ] || exit 83
case "$*" in *proxy.example*) exit 84 ;; esac
while [ "$#" -gt 0 ]; do
  case "$1" in
    --output) shift; body=$1 ;;
    https://*) url=$1 ;;
  esac
  shift
done
[ "$url" = "https://registry.npmjs.org/$PACKAGE" ] || exit 85
printf '%s' "$RESPONSE" >"$body"
printf '%s' "$STATUS"
exit "$EXIT"
''');
  await Process.run('chmod', ['700', curl.path]);
  return _Host((script) async {
    final process = await Process.start(
      '/bin/sh',
      ['-s'],
      environment: {
        'HOME': dir.path,
        'TMPDIR': dir.path,
        'PATH': dir.path,
        'EXPECTED_PROXY': proxy,
        'PACKAGE': package,
        'RESPONSE': response,
        'STATUS': status,
        'EXIT': '$exit',
        for (final k in [
          'HTTPS_PROXY',
          'https_proxy',
          'ALL_PROXY',
          'all_proxy',
          'HTTP_PROXY',
          'http_proxy',
          'NO_PROXY',
          'no_proxy',
        ])
          k: 'inherited',
      },
      includeParentEnvironment: false,
    );
    process.stdin.write(script);
    await process.stdin.close();
    final out = await process.stdout.transform(utf8.decoder).join();
    final err = await process.stderr.transform(utf8.decoder).join();
    expect(await process.exitCode, 0, reason: err);
    expect(err, isEmpty);
    expect(
      dir.listSync(),
      hasLength(4),
      reason: 'temporary metadata must be removed',
    );
    return out;
  });
}

void main() {
  test(
    'server direct ignores inherited proxies and returns compact stable Codex versions',
    () async {
      final host = await _shell(package: '%40openai%2Fcodex');
      expect(await RemoteVersionCatalog(host).fetch(AgentKind.codex), [
        '0.200.1',
        defaultCodexVersion,
        '0.170.0',
      ]);
    },
    skip: Platform.isWindows,
  );

  test(
    'server proxy is confined to curl, supports Python fallback and Claude filtering',
    () async {
      const proxy = "https://a'b@proxy.example:8443";
      final host = await _shell(
        package: '%40anthropic-ai%2Fclaude-code',
        proxy: proxy,
        python: true,
        response:
            '{"versions":{"3.0.0":{},"2.0.10":{},"2.1.4":{},"2.1.30":{},"2.1.5-dev":{}}}',
      );
      expect(
        await RemoteVersionCatalog(
          host,
        ).fetch(AgentKind.claudeCode, proxyUrl: proxy),
        [defaultClaudeCodeVersion, '2.1.30', '2.1.4'],
      );
    },
    skip: Platform.isWindows,
  );

  test(
    'HTTP failure, proxy rejection, timeout and invalid metadata are actionable',
    () async {
      for (final (status, code, hint) in [
        ('429 000', 0, '频繁'),
        ('503 000', 0, '503'),
        ('000 407', 56, '代理'),
        ('000 000', 28, '超时'),
        ('200 000', 0, '有效'),
      ]) {
        final host = await _shell(
          package: 'opencode-ai',
          status: status,
          exit: code,
          response: '<html>private body</html>',
        );
        await expectLater(
          RemoteVersionCatalog(host).fetch(AgentKind.openCode),
          throwsA(
            isA<StateError>()
                .having((e) => e.message, 'safe status', contains(hint))
                .having(
                  (e) => e.message,
                  'no response body',
                  isNot(contains('private')),
                ),
          ),
        );
      }
    },
    skip: Platform.isWindows,
  );

  test('invalid or empty explicit proxies never send an SSH script', () async {
    final host = _Host((_) async => '');
    for (final proxy in [
      '',
      '   ',
      'socks://proxy.example:8000',
      'http://bad\naddress',
      'http://a:90000',
      'https://a/path',
      'http://a?query',
    ]) {
      await expectLater(
        RemoteVersionCatalog(host).fetch(AgentKind.codex, proxyUrl: proxy),
        throwsArgumentError,
      );
    }
    expect(host.calls, 0);
  });

  test('SSH errors and unsolicited output stay out of the UI', () async {
    for (final host in [
      _Host((_) async => throw StateError('private stderr')),
      _Host((_) async => 'AGENT_VERSIONS=private response'),
    ]) {
      await expectLater(
        RemoteVersionCatalog(host).fetch(AgentKind.codex),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'no server text',
            isNot(contains('private')),
          ),
        ),
      );
    }
    final timedOut = _Host((_) async => throw StateError('远程命令执行超时'));
    await expectLater(
      RemoteVersionCatalog(timedOut).fetch(AgentKind.codex),
      throwsA(isA<TimeoutException>()),
    );
  });

  test(
    'SSH candidates are filtered again and never crowd out the app default',
    () async {
      final host = _Host(
        (_) async =>
            'banner\nAGENT_VERSIONS=${jsonEncode([for (var i = 0; i < 160; i++) '2.0.$i', null, '3.0.0-alpha', 'malformed', '2.0.159'])}\n',
      );
      final result = await RemoteVersionCatalog(host).fetch(AgentKind.openCode);
      expect(result, hasLength(100));
      expect(result.first, '2.0.159');
      expect(result.last, defaultOpenCodeVersion);
    },
  );
}
