import 'package:flutter/foundation.dart';

import '../domain/server_process.dart';
import 'server_connection_manager.dart';
import 'ssh_server_client.dart';

/// Separate from the status script. Only runs on the process page.
/// Procps supplies user-facing columns. Minimal Linux hosts without procps
/// still get the process list, identity and kernel flags via procfs.
const serverProcessScript = r'''
export LC_ALL=C
{
read -r up unused < /proc/uptime || exit 1
read -r a b c unused < /proc/loadavg || exit 1
echo "PROCS $up $a $b $c"
if ps -p "$$" -o pcpu= >/dev/null 2>&1; then
  ps -eo pid=,user:32=,pcpu=,pmem=,vsz=,rss=,tty=,stat=,time=,etime=,args= --cols 656
else
  for d in /proc/[0-9]*; do echo "${d##*/} - - - - - - - - -"; done
fi | awk '
$1 ~ /^[0-9]+$/ && NF>=10 {
  p=$1; base="/proc/"p"/"; file=base"stat"
  ok=(getline stat < file); close(file)
  if(ok<=0 || stat !~ /^[0-9]+ \(.*\) /)next
  sub(/^[0-9]+ \(/,"",stat)
  match(stat,/^.*\) /)
  name=substr(stat,1,RLENGTH-2)
  if(split(substr(stat,RLENGTH+1),s," ")<20)next
  kernel=int(s[7]/2097152)%2
  r="-"; w="-"; file=base"io"
  while((getline pair < file)>0){
    split(pair,v," ")
    if(v[1]=="read_bytes:")r=v[2]
    if(v[1]=="write_bytes:")w=v[2]
  }
  close(file)
  state=$8=="-"?s[1]:$8
  cmd=$0
  for(i=0;i<10;i++) sub(/^[[:space:]]*[^[:space:]]+[[:space:]]*/,"",cmd)
  gsub(/[[:cntrl:]]/," ",name); gsub(/[[:cntrl:]]/," ",cmd)
  if(length(cmd)>512)cmd=substr(cmd,1,509)"..."
  if(tolower(cmd) ~ /(token|password|passwd|authorization|secret|api[_-]?key|bearer|private[_-]?key|:\/\/[^ /]+@)/)cmd=name" [hidden]"
  out=p"\t"s[2]"\t"$2"\t"$3"\t"$4"\t"$5"\t"$6"\t"$7"\t"state"\t"s[17]"\t"s[18]"\t"$9"\t"$10"\t"s[20]"\t"r"\t"w"\t"kernel"\t"name"\t"cmd
  bytes+=length(out)+1
  if(++n>16384 || bytes>4100000){print "TRUNCATED"; exit}
  print out
}'
echo END_PROCS
} 2>/dev/null
''';

ServerProcessSnapshot parseServerProcesses(
  String output, {
  ServerProcessSnapshot? previous,
}) {
  const invalid = FormatException('无法解析进程数据');
  if (output.length > 4 * 1024 * 1024) throw invalid;
  final lines = output.split('\n');
  final start = lines.indexWhere((l) => l.startsWith('PROCS '));
  final end = lines.indexOf('END_PROCS', start + 1);
  if (start < 0 ||
      end < 0 ||
      end - start > 16386 ||
      (end - start == 16386 && lines[end - 1] != 'TRUNCATED')) {
    throw invalid;
  }
  final head = lines[start].split(' ');
  if (head.length != 5) throw invalid;
  double? number(String value) {
    final x = double.tryParse(value);
    return x != null && x.isFinite && x >= 0 ? x : null;
  }

  int? count(String value) {
    final x = int.tryParse(value, radix: 10);
    return x == null || x < 0 ? null : x;
  }

  int? bytes(String value) {
    final x = count(value);
    return x == null || x > 0x1fffffffffffff ? null : x * 1024;
  }

  final up = number(head[1]);
  if (up == null || up > 1e10) throw invalid;
  final elapsed = up - (previous?.uptime ?? up);
  final old = {
    if (previous != null && elapsed > 0)
      for (final p in previous.processes) p.pid: p,
  };
  int? speed(int? value, int? before) =>
      before == null || value == null || before > value || elapsed < .001
      ? null
      : ((value - before) / elapsed).round();
  final result = <ServerProcessInfo>[];
  final seen = <int>{};
  final controls = RegExp(r'[\x00-\x08\x0a-\x1f\x7f]');
  bool truncated = false;
  for (var i = start + 1; i < end; i++) {
    final line = lines[i];
    if (line == 'TRUNCATED') {
      truncated = true;
      continue;
    }
    if (line.length > 1024 || controls.hasMatch(line)) continue;
    final f = line.split('\t');
    if (f.length != 19 || f[17].isEmpty) continue;
    final pid = count(f[0]);
    if (pid == null || pid == 0 || pid > 4194304 || !seen.add(pid)) continue;
    final ticks = count(f[13]);
    final prior = ticks != null && old[pid]?.startTicks == ticks
        ? old[pid]
        : null;
    final read = count(f[14]), write = count(f[15]);
    String? optional(int index) => f[index] == '-' ? null : f[index];
    result.add(
      ServerProcessInfo(
        pid: pid,
        ppid: count(f[1]),
        user: optional(2) ?? '—',
        cpuPercent: number(f[3]),
        memoryPercent: number(f[4]),
        virtualBytes: bytes(f[5]),
        rssBytes: bytes(f[6]),
        tty: optional(7),
        state: optional(8),
        nice: int.tryParse(f[9], radix: 10),
        threads: count(f[10]),
        cpuTime: optional(11),
        elapsed: optional(12),
        startTicks: ticks,
        readBytes: read,
        writeBytes: write,
        readBytesPerSecond: speed(read, prior?.readBytes),
        writeBytesPerSecond: speed(write, prior?.writeBytes),
        kernel: f[16] != '0',
        name: f[17],
        command: f[18].isEmpty
            ? f[17]
            : f[18].replaceFirst(' [hidden]', ' [参数已隐藏]'),
      ),
    );
  }
  if (result.isEmpty) throw invalid;
  return ServerProcessSnapshot(
    processes: result,
    uptime: up,
    load1: number(head[2]),
    load5: number(head[3]),
    load15: number(head[4]),
    truncated: truncated,
  );
}

/// No free-form input from process names, users, or commands reaches the shell.
/// A pidfd pins the target while checking start time and delivering the signal.
/// On older hosts, repeat the identity check immediately before the shell builtin.
String serverProcessSignalScript(
  ServerProcessInfo target,
  ProcessSignal signal,
) {
  if (!target.canSignal) throw StateError('该进程无法操作');
  final header =
      'set -- ${target.pid} ${target.startTicks} ${signal.name.toUpperCase()}\n';
  return header +
      r'''
if command -v python3 >/dev/null 2>&1; then
  python3 -I -S - "$@" <<'PY'
import os, sys, signal
pid, tick, kind = sys.argv[1:]
try:
    if not hasattr(os, 'pidfd_open') or not hasattr(signal, 'pidfd_send_signal'):
        sys.exit(77)
    try:
        fd = os.pidfd_open(int(pid))
    except OSError as e:
        if e.errno == 38:
            sys.exit(77)
        raise
    with open('/proc/' + pid + '/stat', 'rb') as stat:
        fields = stat.read().rsplit(b') ',1)[-1].split()
    if fields[19].decode() != tick or int(fields[6]) & 2097152 or fields[0] == b'Z':
        print('STALE')
    else:
        signal.pidfd_send_signal(fd, getattr(signal, 'SIG' + kind))
        print('SENT')
except (FileNotFoundError, ProcessLookupError):
    print('STALE')
except PermissionError:
    print('DENIED')
except Exception:
    print('FAILED')
PY
  [ "$?" = 77 ] || exit 0
fi
pid=$1; tick=$2; kind=$3
set -f
if ! IFS= read -r stat < "/proc/$pid/stat"; then echo STALE; exit; fi
set -- ${stat##*) }
if [ "${20}" != "$tick" ] || [ "$1" = Z ] || [ "$(($7 & 2097152))" != 0 ]; then
  echo STALE
elif kill -s "$kind" "$pid" 2>/dev/null; then echo SENT
elif [ ! -d "/proc/$pid" ]; then echo STALE
else echo DENIED; fi
''';
}

enum ProcessSignalResult { sent, stale, denied, failed }

Future<String> _run(ServerConnectionLease lease, String script, int maxBytes) {
  final run = switch (lease.client) {
    RemoteServerScriptClient c => c.runShellScript,
    final c => c.run,
  };
  return run(
    script,
    timeout: const Duration(seconds: 12),
    maxOutputBytes: maxBytes,
  );
}

Future<ServerProcessSnapshot> readServerProcesses(
  ServerConnectionLease lease, {
  ServerProcessSnapshot? previous,
}) async {
  final output = await _run(lease, serverProcessScript, 4 * 1024 * 1024);
  // Large process tables can otherwise block gestures on the UI isolate.
  if (output.length > 128 * 1024) {
    return compute(_parseTable, (output, previous));
  }
  return parseServerProcesses(output, previous: previous);
}

ServerProcessSnapshot _parseTable((String, ServerProcessSnapshot?) input) =>
    parseServerProcesses(input.$1, previous: input.$2);

Future<ProcessSignalResult> sendProcessSignal(
  ServerConnectionLease lease,
  ServerProcessInfo target,
  ProcessSignal signal,
) async {
  final response = await _run(
    lease,
    serverProcessSignalScript(target, signal),
    1024,
  );
  return switch (response.trim()) {
    'SENT' => ProcessSignalResult.sent,
    'STALE' => ProcessSignalResult.stale,
    'DENIED' => ProcessSignalResult.denied,
    _ => ProcessSignalResult.failed,
  };
}
