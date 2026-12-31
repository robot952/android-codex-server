import 'package:flutter/foundation.dart';

import '../domain/server_system.dart';
import 'server_connection_manager.dart';
import 'ssh_server_client.dart';

// Filter on the host. Cron command bodies, arguments, environment assignments,
// account password columns and unit environment variables never cross SSH.
const _jobs = r'''
status_jobs() {
  if data=$(crontab -l 2>&1); then :
  else
    case "$data" in
      "no crontab for "*) data=;;
      *) return 1;;
    esac
  fi
  printf '%s\n' "$data" | awk -v mode="$1" '
    function field(s, col) {
      if (col==4) gsub(/jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec/, "1", s)
      if (col==5) gsub(/sun|mon|tue|wed|thu|fri|sat/, "1", s)
      return s ~ /^[0-9*][0-9*,\/~-]*$/ && length(s)<=96
    }
    {
      enabled=!sub(/^[ \t]*#+[ \t]*/, "")
      if ($1 ~ /^@(reboot|yearly|annually|monthly|weekly|daily|midnight|hourly)$/ && NF>=2) {
        schedule=$1; cmd=$2
      } else {
        if (NF<6) next
        schedule=""
        for (i=1;i<=5;i++) {
          if (!field(tolower($i),i)) next
          schedule=schedule (i==1 ? "" : " ") $i
        }
        cmd=$6
      }
      total++; live+=enabled
      if (mode=="summary") next
      if (cmd !~ /^[[:alnum:]_.+\/-]+$/) cmd="-"
      sub(/^.*\//,"",cmd)
      if (cmd !~ /^[[:alnum:]_.+-]+$/ || length(cmd)>64) cmd="-"
      printf "job\t%d\t%d\t%s\t%s\n",NR,enabled,schedule,cmd
    }
    END {if (mode=="summary") print live+0,total+0}'
}
''';

const _accounts = r'''
status_accounts() {
  [ -r /etc/passwd ] && [ -r /etc/group ] || return 1
  uidRange=$(awk '$1=="UID_MIN" {a=$2} $1=="UID_MAX" {b=$2} END {print a,b}' /etc/login.defs)
  awk -F: -v range="$uidRange" -v mode="$1" '
    BEGIN {
      split(range,limit," ")
      low=limit[1]+0>0 ? limit[1]+0 : 1000
      high=limit[2]+0>=low ? limit[2]+0 : 60000
    }
    $1=="" || $3!~/^[0-9]+$/ {next}
    FILENAME=="/etc/group" && NF==4 {
      groups++
      if ($1=="sudo" || $1=="wheel") {
        privileged[$3]=1
        n=split($4,list,",")
        for (i=1;i<=n;i++) admin[list[i]]=1
      }
      if (mode!="summary") printf "group\t%s\t%s\t%s\n",$1,$3,$4
      next
    }
    FILENAME=="/etc/passwd" && NF==7 && $4~/^[0-9]+$/ {
      a=($3+0==0 || $1 in admin || $4 in privileged)
      s=(!a && ($3+0<low || $3+0>high))
      if (a) admins++; else if (s) sys++; else regular++
      if (mode!="summary") printf "user\t%s\t%s\t%s\t%s\t%s\t%d\t%d\n",$1,$3,$4,$6,$7,a,s
    }
    END {if (mode=="summary") print admins+0,regular+0,sys+0,groups+0}' /etc/group /etc/passwd
}
''';

const _systemctl = r'''
status_ctl() {
  if command -v timeout >/dev/null; then timeout 4 systemctl --no-pager "$@"
  else systemctl --no-pager "$@"; fi
}
''';

// list-units is considerably cheaper than inspecting every loaded service.
// Query the exit status of only the first failed unit on the summary page.
const _serviceCounts = r'''
status_service_counts() {
  units=$(status_ctl list-units --type=service --all --no-legend --plain --full) || return 1
  counts=$(printf '%s\n' "$units" | awk '
    $1~/^[[:alnum:]_.:@\\-]+[.]service$/ && NF>=4 {
      n++
      if ($4=="running") running++
      if ($3=="failed" && ++failed==1) name=$1
    }
    END {print failed+0,running+0,n+0,(name==""?"-":name)}') || return 1
  set -- $counts
  status=-
  if [ "$1" != 0 ]; then
    status=$(status_ctl show -p ExecMainCode,ExecMainStatus -- "$4" | awk -F= '
      $1=="ExecMainCode" {code=$2}
      $1=="ExecMainStatus" {value=$2}
      END {print (code==1 && value~/^[0-9]+$/ ? value : "-")}')
  fi
  printf '%s %s\n' "$counts" "$status"
}
''';

const _services = r'''
status_services() {
  records=$(status_ctl show --all -p Id,LoadState,ActiveState,SubState,ExecMainCode,ExecMainStatus -- '*.service') || return 1
  printf '%s\n' "$records" | awk -F= '
    function emit() {
      if (name~/[.]service$/ && active!="")
        printf "service\t%s\t%s\t%s\t%s\t%s\n",name,load,active,substate,(code==1 && result~/^[0-9]+$/ ? result : "-")
      name=load=active=substate=code=result=""
    }
    /^$/ {emit()}
    $1=="Id" {name=$2}
    $1=="LoadState" {load=$2}
    $1=="ActiveState" {active=$2}
    $1=="SubState" {substate=$2}
    $1=="ExecMainCode" {code=$2}
    $1=="ExecMainStatus" {result=$2}
    END {emit()}'
}
''';

/// Append only to the slow status script, never to the fast counters poll.
const serverSystemSummaryScript =
    '$_jobs$_accounts$_systemctl$_serviceCounts'
    r'''
(
  export LC_ALL=C
  jobs=$(status_jobs summary) || jobs="- -"
  services=$(status_service_counts) || services="- - - - -"
  users=$(status_accounts summary) || users="- - - -"
  printf 'system %s %s %s\n' "$jobs" "$services" "$users"
) 2>/dev/null
''';

String serverSystemScript(ServerSystemKind kind) {
  final probe = switch (kind) {
    ServerSystemKind.jobs => _jobs,
    ServerSystemKind.services => _systemctl + _services,
    ServerSystemKind.accounts => _accounts,
  };
  return 'export LC_ALL=C\n$probe\necho CODEX_SYSTEM ${kind.name}\n'
      '{ status_${kind.name} detail || echo UNAVAILABLE; } 2>/dev/null '
      r'''| awk '
        length($0)>4096 {skipped=1; next}
        {size+=length($0)+1}
        NR>4096 || size>1000000 {skipped=1; exit}
        {print}
        END {if (skipped) print "TRUNCATED"}'
echo END_SYSTEM
''';
}

int? _count(String value) {
  final number = int.tryParse(value, radix: 10);
  return number == null || number < 0 || number > 0xffffffff ? null : number;
}

final _unit = RegExp(r'^[A-Za-z0-9_.:@\\-]{1,247}\.service$');
final _state = RegExp(r'^[a-z][a-z0-9-]{0,47}$');
final _label = RegExp(r'^[A-Za-z0-9_.+-]{1,64}$');
final _schedule = RegExp(
  r'^(@[a-z]+|[0-9a-zA-Z*/,~-]+( [0-9a-zA-Z*/,~-]+){4})$',
);
final _control = RegExp(r'[\x00-\x08\x0a-\x1f\x7f]');

ServerSystemSummary parseServerSystemSummary(String line) {
  if (line.length > 512) return const ServerSystemSummary();
  final fields = line.split(' ');
  if (fields.length != 12 || fields[0] != 'system') {
    return const ServerSystemSummary();
  }
  final failed = _count(fields[3]);
  final unit = failed != null && failed > 0 && _unit.hasMatch(fields[6])
      ? fields[6]
      : null;
  return ServerSystemSummary(
    jobsEnabled: _count(fields[1]),
    jobsTotal: _count(fields[2]),
    servicesFailed: failed,
    servicesRunning: _count(fields[4]),
    servicesTotal: _count(fields[5]),
    failedUnit: unit,
    failedExitCode: unit == null ? null : _count(fields[7]),
    admins: _count(fields[8]),
    regular: _count(fields[9]),
    system: _count(fields[10]),
    groups: _count(fields[11]),
  );
}

const _maxBytes = 1024 * 1024;

ServerSystemSnapshot parseServerSystem(String output, ServerSystemKind kind) {
  const invalid = FormatException('无法读取系统信息');
  if (output.length > _maxBytes) throw invalid;
  final lines = output.split(RegExp(r'\r?\n'));
  final start = lines.indexOf('CODEX_SYSTEM ${kind.name}');
  final end = lines.indexOf('END_SYSTEM', start + 1);
  if (start < 0 ||
      end < 0 ||
      end - start > 4098 ||
      (end - start == 4098 && lines[end - 1] != 'TRUNCATED')) {
    throw invalid;
  }
  final jobs = <ServerJob>[];
  final services = <ServerService>[];
  final users = <ServerUser>[];
  final groups = <ServerGroup>[];
  var truncated = false;
  for (int i = start + 1; i < end; i++) {
    final line = lines[i];
    if (line == 'UNAVAILABLE') throw invalid;
    if (line == 'TRUNCATED' || line.length > 4096 || _control.hasMatch(line)) {
      truncated = true;
      continue;
    }
    final f = line.split('\t');
    if (kind == ServerSystemKind.jobs && f.length == 5 && f.first == 'job') {
      final n = _count(f[1]);
      if (n != null &&
          n > 0 &&
          (f[2] == '0' || f[2] == '1') &&
          _schedule.hasMatch(f[3]) &&
          _label.hasMatch(f[4])) {
        jobs.add((
          name: f[4] == '-' ? '任务' : f[4],
          schedule: f[3],
          enabled: f[2] == '1',
          line: n,
        ));
        continue;
      }
    } else if (kind == ServerSystemKind.services &&
        f.length == 6 &&
        f.first == 'service') {
      if (_unit.hasMatch(f[1]) && f.getRange(2, 5).every(_state.hasMatch)) {
        services.add((
          name: f[1],
          load: f[2],
          active: f[3],
          sub: f[4],
          exitCode: _count(f[5]),
        ));
        continue;
      }
    } else if (kind == ServerSystemKind.accounts &&
        f.length >= 4 &&
        f[1].isNotEmpty) {
      if (f.first == 'user' && f.length == 8) {
        final uid = _count(f[2]), gid = _count(f[3]);
        if (uid != null &&
            gid != null &&
            const {('0', '0'), ('0', '1'), ('1', '0')}.contains((f[6], f[7]))) {
          users.add((
            name: f[1],
            uid: uid,
            gid: gid,
            home: f[4],
            shell: f[5],
            admin: f[6] == '1',
            system: f[7] == '1',
          ));
          continue;
        }
      }
      if (f.first == 'group' && f.length == 4) {
        final gid = _count(f[2]);
        if (gid != null) {
          groups.add((
            name: f[1],
            gid: gid,
            members: f[3].isEmpty ? const <String>[] : f[3].split(','),
          ));
          continue;
        }
      }
    }
    truncated = true;
  }
  return ServerSystemSnapshot(
    kind: kind,
    jobs: jobs,
    services: services,
    users: users,
    groups: groups,
    truncated: truncated,
  );
}

Future<ServerSystemSnapshot> readServerSystem(
  ServerConnectionLease lease,
  ServerSystemKind kind,
) async {
  final run = switch (lease.client) {
    RemoteServerScriptClient c => c.runShellScript,
    final c => c.run,
  };
  final output = await run(
    serverSystemScript(kind),
    timeout: const Duration(seconds: 10),
    maxOutputBytes: _maxBytes,
  );
  if (output.length > 128 * 1024) {
    return compute(_parseLargeTable, (output, kind));
  }
  return parseServerSystem(output, kind);
}

ServerSystemSnapshot _parseLargeTable((String, ServerSystemKind) args) =>
    parseServerSystem(args.$1, args.$2);
