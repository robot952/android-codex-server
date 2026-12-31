import 'dart:io';

import 'package:codex_remote/src/domain/server_system.dart';
import 'package:codex_remote/src/ssh/server_system.dart';
import 'package:codex_remote/src/ssh/ssh_server_client.dart';
import 'package:flutter_test/flutter_test.dart';

class _Host extends Fake
    implements RemoteServerClient, RemoteServerScriptClient {
  final requests = <(String, Duration, int)>[];
  String output = '';

  @override
  Future<String> runShellScript(
    String script, {
    Duration timeout = Duration.zero,
    int maxOutputBytes = 0,
  }) async {
    requests.add((script, timeout, maxOutputBytes));
    return output;
  }
}

// Shell fixtures replace *all* host sources, including the user database.
const _fixtures = r'''
crontab() {
  [ "$1" = "-l" ] || return 1
  cat <<'CRON'
MAILTO=omit-me
# sample comment
0 4 * Jan-Mar MON-FRI /opt/tools/backup --arg omit-me
# 1-5/2 12 * * * /bin/task omit-me
# @reboot /bin/check
@daily PARAM=omit-me /bin/tool
@monthly /bin/demo
CRON
}
timeout() {
  shift
  "$@"
}
systemctl() {
  case "$*" in
    *list-units*) cat <<'LIST'
    demo-a.service loaded failed failed Demonstration job
    demo-b.service loaded failed failed Second failed job
    demo_c.service loaded active running Active job
    sleep.service loaded inactive dead Another job
LIST
    ;;
    *demo-a.service) printf 'ExecMainCode=1\nExecMainStatus=3\n';;
    *show*) cat <<'SHOW'
ExecMainCode=1
ExecMainStatus=3
Id=demo-a.service
LoadState=loaded
ActiveState=failed
SubState=failed

Id=second.service
LoadState=loaded
ActiveState=failed
SubState=failed
ExecMainCode=2
ExecMainStatus=15
SHOW
    ;;
    *) return 1;;
  esac
}
''';

void main() {
  const jobs = ServerSystemKind.jobs,
      services = ServerSystemKind.services,
      accounts = ServerSystemKind.accounts;
  test(
    'unavailable counts are distinct from zero and failed units are validated',
    () {
      final s = parseServerSystemSummary('system 0 2 - - - - - 2 1 64 4');
      expect(s.jobsEnabled, 0);
      expect(s.jobsTotal, 2);
      expect(s.servicesFailed, isNull);
      expect(s.failedUnit, isNull);
      expect((s.admins, s.regular, s.system, s.groups), (2, 1, 64, 4));
      for (final line in [
        'system 0 2 1 1 2 demo.service - 0',
        'system 0 2 1 2 3 bad;unit.service 1 1 1 1 1',
        'system 0 2 0 2 3 stale.service 1 1 1 1 1',
      ]) {
        final v = parseServerSystemSummary(line);
        expect(v.failedUnit, isNull);
        expect(v.failedExitCode, isNull);
      }
    },
  );

  test(
    'only the requested page is read over the limited script transport',
    () async {
      final host = _Host();
      for (final kind in ServerSystemKind.values) {
        host.output = 'CODEX_SYSTEM ${kind.name}\nEND_SYSTEM\n';
        final v = await readServerSystem((client: host, generation: 3), kind);
        expect(v.kind, kind);
        expect(v.truncated, isFalse);
        final (script, timeout, limit) = host.requests.last;
        expect(script, serverSystemScript(kind));
        expect(timeout, const Duration(seconds: 10));
        expect(limit, 1 << 20);
        expect(script.contains('crontab -l'), kind == jobs);
        expect(script.contains('systemctl'), kind == services);
        expect(script.contains('/etc/group'), kind == accounts);
        expect(script.contains('/etc/shadow'), isFalse);
      }
      expect(host.requests.length, 3);
    },
  );

  test(
    'malformed records are omitted, unknown and oversized responses fail',
    () {
      const output =
          'CODEX_SYSTEM jobs\n'
          'job\t1\t1\t@daily\tclean\n'
          'job\t2\t1\t@weekly\tinvalid name\n'
          'job\t3\t2\t@daily\tno\n'
          'TRUNCATED\nEND_SYSTEM\n';
      final data = parseServerSystem(output, jobs);
      expect(data.jobs.single.name, 'clean');
      expect(data.truncated, isTrue);
      for (final bad in [
        output,
        'CODEX_SYSTEM services\nUNAVAILABLE\nEND_SYSTEM',
        'CODEX_SYSTEM services\n',
        '1' * ((1 << 20) + 1),
        'CODEX_SYSTEM services\n${'a\n' * 4099}END_SYSTEM\n',
      ]) {
        expect(() => parseServerSystem(bad, services), throwsFormatException);
      }
    },
  );

  group('host filters', () {
    late Directory dir;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('server-system-fixture-');
      File(
        '${dir.path}/group',
      ).writeAsStringSync('staff:omit-me:10:\nsudo:omit-me:20:ops,dev\n');
      File('${dir.path}/passwd').writeAsStringSync(
        'root:omit-me:0:0:omit-me:/root:/bin/sh\n'
        'svc:omit-me:1000:10::/:/bin/false\n'
        'demo:omit-me:2000:10::/home/demo:/bin/sh\n'
        'ops:omit-me:2001:10::/home/ops:/bin/sh\n'
        'wheel:omit-me:2002:20::/home/wheel:/bin/sh\n',
      );
      File(
        '${dir.path}/login.defs',
      ).writeAsStringSync('UID_MIN 2000\nUID_MAX 60000\n');
    });
    tearDown(() => dir.deleteSync(recursive: true));

    String run(String script, {String extra = ''}) {
      final source = script.replaceAll('/etc/', './');
      final r = Process.runSync('/bin/sh', [
        '-c',
        '$_fixtures$extra\n$source',
      ], workingDirectory: dir.path);
      expect(r.exitCode, 0);
      final out = r.stdout as String;
      expect(out, isNot(contains('omit-me')));
      return out;
    }

    test('summary contains only counters, first failure and its status', () {
      final out = run(serverSystemSummaryScript);
      expect(out.trim(), 'system 3 5 2 1 4 demo-a.service 3 3 1 1 2');
      final summary = parseServerSystemSummary(out.trim());
      expect(summary.servicesTotal, 4);
      expect(summary.servicesRunning, 1);
      expect(summary.servicesFailed, 2);
      expect(summary.failedUnit, 'demo-a.service');
      expect(summary.failedExitCode, 3);
    });
    test(
      'personal cron keeps schedules, executable labels and disabled entries',
      () {
        final data = parseServerSystem(run(serverSystemScript(jobs)), jobs);
        expect(data.jobs.first, (
          line: 3,
          enabled: true,
          schedule: '0 4 * Jan-Mar MON-FRI',
          name: 'backup',
        ));
        expect(data.jobs.map((job) => job.name), [
          'backup',
          'task',
          'check',
          '任务',
          'demo',
        ]);
        expect(data.jobs.where((j) => !j.enabled).map((e) => e.line), [4, 5]);
        expect(data.truncated, isFalse);
      },
    );
    test('no crontab and permission failure have different results', () {
      const none = 'crontab() { echo "no crontab for fixture" >&2; return 1; }';
      const denied = 'crontab() { return 1; }\nsystemctl() { return 1; }';
      final empty = parseServerSystem(
        run(serverSystemScript(jobs), extra: none),
        jobs,
      );
      expect(empty.jobs, isEmpty);
      for (final kind in [jobs, services]) {
        expect(
          () => parseServerSystem(
            run(serverSystemScript(kind), extra: denied),
            kind,
          ),
          throwsFormatException,
        );
      }
      final s = parseServerSystemSummary(
        run(serverSystemSummaryScript, extra: denied).trim(),
      );
      expect(s.jobsEnabled, isNull);
      expect(s.servicesTotal, isNull);
      expect(s.admins, 3);
    });
    test('a signal number is never reported as a service exit code', () {
      final data = parseServerSystem(
        run(serverSystemScript(services)),
        services,
      );
      expect(data.services.map((e) => e.exitCode), [3, null]);
      expect(data.services.first.active, 'failed');
    });
    test(
      'uses local UID ranges and both primary and supplementary group membership',
      () {
        final data = parseServerSystem(
          run(serverSystemScript(accounts)),
          accounts,
        );
        expect(data.groups.first.members, isEmpty);
        expect(data.groups.last.members, ['ops', 'dev']);
        expect(data.users.where((u) => u.admin).map((e) => e.name), [
          'root',
          'ops',
          'wheel',
        ]);
        expect(data.users.where((u) => u.system).single.name, 'svc');
        final user = data.users[2];
        expect(
          (user.uid, user.gid, user.shell, user.home),
          (2000, 10, '/bin/sh', '/home/demo'),
        );
        expect(data.truncated, isFalse);
      },
    );
  }, skip: !Platform.isLinux);
}
