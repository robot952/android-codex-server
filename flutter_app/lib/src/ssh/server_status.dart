import '../domain/server_status.dart';

// A single non-interactive Linux sample. The fast path reads only procfs
// counters and gauges. Device-mapper, partitions and loop devices
// must not be added to the physical disk counters a second time.
const _live = r'''
export LC_ALL=C
{
echo CODEX_STATUS
awk '
FILENAME=="/proc/uptime" {print "up",$1}
FILENAME=="/proc/loadavg" {print "load",$1,$2,$3}
/^cpu[0-9]* / && ++n<=257 {
  printf "%s %.0f %.0f\n",$1,$2+$3+$4+$5+$6+$7+$8+$9,$5+$6
}
/^(MemTotal|MemAvailable|SwapTotal|SwapFree):/ {print $1,$2}
' /proc/uptime /proc/loadavg /proc/stat /proc/meminfo
awk '$3~/^((sd|vd|hd|xvd)[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$/ &&
  ++n<=64 {print "disk",$3,$6,$10}' /proc/diskstats
awk '$2=="00000000" && (!i || ($7+0)<m) {i=$1;m=$7+0}
  END{if(i)print "default",i}' /proc/net/route
awk 'NR>2 {sub(/:/," ")}
  NR>2 && $1!="lo" && ++n<=32 {print "net",$1,$2,$10}' /proc/net/dev
''';

const _details = r'''
echo details
uname -r | awk '{print "kernel",$1}'
uname -m | awk '{print "arch",$1}'
awk '{print "host",$1}' /proc/sys/kernel/hostname
awk -F'"' '/^PRETTY_NAME=/{print "os",$2;exit}' /etc/os-release
awk -F': ' '/^(model name|Hardware)[ \t]*:/{print "model",$2;exit}' /proc/cpuinfo
ps -eo pid=,pcpu=,pmem=,comm= --sort=-pcpu | awk 'NR<=5 {
  pid=$1;c=$2;m=$3;$1=$2=$3="";print "ps",pid,c,m,substr($0,4)
}'
df -lPTk | awk 'NR>1 && $2!~/^(tmpfs|devtmpfs|squashfs|efivarfs|ramfs)$/ &&
  $3>0 && length($0)<512 && ++n<=24 {
  mount=$7;for(i=8;i<=NF;i++)mount=mount" "$i
  print "fs",$2,$3,$4,mount
}'
cat /proc/net/tcp /proc/net/tcp6 | awk '
  $1=="sl"{seen=1} $4=="01"{e++} $4=="0A"{l++} $4=="06"{w++}
  END{if(seen)print "tcp",e+0,l+0,w+0}'

n=0
for f in /sys/class/hwmon/hwmon*/temp*_input; do
  [ -r "$f" ] && read -r t < "$f" || continue
  read -r chip < "${f%/*}/name" || continue
  read -r label < "${f%_input}_label" || label=${f##*/}
  printf 'temp %s %s %s\n' "$t" "$chip" "$label"
  n=$((n+1)); [ "$n" -lt 24 ] || break
done
n=0
for f in /sys/class/drm/card[0-9]*/device/gpu_busy_percent; do
  [ -r "$f" ] && read -r busy < "$f" || continue
  d=${f%/*}
  read -r used < "$d/mem_info_vram_used" || used=-
  read -r total < "$d/mem_info_vram_total" || total=-
  card=${d%/*}
  echo "gpu $busy $used $total ${card##*/}"
  n=$((n+1)); [ "$n" -lt 8 ] || break
done
''';

const _end = r'''
echo CODEX_STATUS_END
} 2>/dev/null
''';

const serverStatusScript = '$_live$_details$_end';

String serverStatusScriptFor(ServerStatus? previous, {DateTime? now}) {
  final at = previous?.detailsAt;
  final age = at == null ? null : (now ?? DateTime.now()).difference(at);
  if (age == null || age.isNegative || age.inSeconds >= 15) {
    return serverStatusScript;
  }
  return '$_live$_end';
}

int? _integer(String? token) {
  final value = int.tryParse(token ?? '', radix: 10);
  return value != null && value >= 0 ? value : null;
}

double? _number(String? token) {
  final value = double.tryParse(token ?? '');
  return value != null && value.isFinite && value >= 0 ? value : null;
}

int? _bytes(String? kib) {
  final value = _integer(kib);
  return value != null && value <= 0x1fffffffffffff ? value * 1024 : null;
}

int? _used(int? total, int? available) =>
    total != null && available != null && available <= total
    ? total - available
    : null;

ServerStatus parseServerStatus(
  String output, {
  ServerStatus? previous,
  DateTime? sampledAt,
}) {
  const invalid = FormatException('服务器未返回有效的 Linux 状态数据');
  if (output.length > 64 * 1024) throw invalid;
  final lines = output.split(RegExp(r'\r?\n'));
  final begin = lines.lastIndexOf('CODEX_STATUS');
  final end = lines.indexOf('CODEX_STATUS_END', begin + 1);
  if (begin < 0 || end < 0) throw invalid;

  final now = sampledAt ?? DateTime.now();
  final fields = <String, String>{};
  final counters = <String, (int, int)>{};
  final processes = <ServerProcess>[];
  final fileSystems = <ServerFileSystem>[];
  final temperatures = <ServerTemperature>[];
  final gpus = <ServerGpu>[];
  final rawCores = <int>[];
  final networks = <String>[];
  final disks = <String>[];
  final controls = RegExp(r'[\x00-\x1f\x7f]');
  final cpuKey = RegExp(r'^cpu[0-9]{0,6}$');
  var details = false;

  for (var i = begin + 1; i < end; i++) {
    final line = lines[i];
    if (line.isEmpty || line.length > 512 || controls.hasMatch(line)) continue;
    final row = line.split(' ');
    switch (row) {
      case ['details']:
        details = true;
      case ['load', final a, final b, final c]:
        fields.addAll({'load1': a, 'load5': b, 'load15': c});
      case ['tcp', final a, final b, final c]:
        fields.addAll({'established': a, 'listening': b, 'timeWait': c});
      case [final key, final a, final b] when cpuKey.hasMatch(key):
        final total = _integer(a);
        final idle = _integer(b);
        if (total == null || idle == null || idle > total) continue;
        if (key != 'cpu') {
          if (rawCores.length >= 256 || counters.containsKey(key)) continue;
          rawCores.add(int.parse(key.substring(3)));
        }
        counters[key] = (total, idle);
      case ['net' || 'disk', final name, final a, final b]:
        final incoming = _integer(a);
        final outgoing = _integer(b);
        final key = '${row.first} $name';
        if (name.isEmpty ||
            name.length > 64 ||
            counters.containsKey(key) ||
            incoming == null ||
            outgoing == null) {
          continue;
        }
        if (row.first == 'net') {
          if (networks.length >= 32) continue;
          networks.add(name);
        } else {
          if (disks.length >= 64) continue;
          disks.add(name);
        }
        counters[key] = (incoming, outgoing);
      case ['ps', final p, final c, final m, ...final rest]:
        final pid = _integer(p);
        final cpu = _number(c);
        final memory = _number(m);
        final name = rest.join(' ').trim();
        if (pid == null ||
            pid == 0 ||
            cpu == null ||
            memory == null ||
            memory > 100 ||
            name.isEmpty ||
            name.length > 64 ||
            processes.length >= 5) {
          continue;
        }
        processes.add((
          pid: pid,
          name: name,
          cpuPercent: cpu,
          memoryPercent: memory,
        ));
      case ['fs', final type, final t, final u, ...final rest]:
        final total = _bytes(t);
        final used = _bytes(u);
        final mount = rest.join(' ');
        if (total == null ||
            total == 0 ||
            used == null ||
            used > total ||
            !mount.startsWith('/') ||
            fileSystems.length >= 24) {
          continue;
        }
        fileSystems.add((
          type: type,
          mount: mount,
          totalBytes: total,
          usedBytes: used,
        ));
      case ['temp', final t, ...final rest]:
        final value = _integer(t);
        final name = rest.join(' ').trim();
        if (value == null ||
            value > 180000 ||
            name.isEmpty ||
            temperatures.length >= 24) {
          continue;
        }
        temperatures.add((name: name, celsius: value / 1000));
      case ['gpu', final b, final u, final t, final name]:
        final busy = _number(b);
        final used = _integer(u);
        final total = _integer(t);
        if (busy == null || busy > 100 || gpus.length >= 8) continue;
        gpus.add((
          name: name,
          busyPercent: busy,
          memoryPercent:
              total != null && total > 0 && used != null && used <= total
              ? used * 100 / total
              : null,
        ));
      case [final key, ...final rest] when rest.isNotEmpty:
        final value = rest.join(' ').trim();
        if (value.isNotEmpty) fields[key] = value;
    }
  }

  final up = _number(fields['up']);
  if (up == null || up > 1e10 || !counters.containsKey('cpu')) throw invalid;
  final uptime = Duration(milliseconds: (up * 1000).round());
  final before = previous?.uptime;
  // Remote uptime avoids client clock drift and variable SSH round-trip time.
  final elapsedMs = before == null ? 0 : (uptime - before).inMilliseconds;
  final sameHost = elapsedMs > 0 ? previous : null;

  (int, int)? delta(String key) {
    final a = sameHost?.counters[key];
    final b = counters[key];
    if (a == null || b == null || b.$1 < a.$1 || b.$2 < a.$2) return null;
    return (b.$1 - a.$1, b.$2 - a.$2);
  }

  double? cpuPercent(String key) {
    final diff = delta(key);
    if (diff == null || diff.$1 == 0 || diff.$2 > diff.$1) return null;
    return (diff.$1 - diff.$2) * 100 / diff.$1;
  }

  (int?, int?) rate(String kind, Iterable<String> names) {
    double read = 0, write = 0;
    var valid = false;
    for (final name in names) {
      final diff = delta('$kind $name');
      if (diff == null) continue;
      valid = true;
      read += diff.$1;
      write += diff.$2;
    }
    if (!valid) return (null, null);
    // /proc/diskstats uses 512-byte sectors, independent of device block size.
    final multiplier = (kind == 'disk' ? 512000 : 1000) / elapsedMs;
    return ((read * multiplier).round(), (write * multiplier).round());
  }

  final memory = _bytes(fields['MemTotal:']);
  final swap = _bytes(fields['SwapTotal:']);
  final (read, write) = rate('disk', disks);
  final primary = fields['default'];
  final (down, upRate) = rate(
    'net',
    primary != null && networks.contains(primary) ? [primary] : networks,
  );
  final interfaces = networks.map((name) {
    final bytes = counters['net $name']!;
    final (rx, tx) = rate('net', [name]);
    return (
      name: name,
      receivedBytes: bytes.$1,
      sentBytes: bytes.$2,
      downloadBytesPerSecond: rx,
      uploadBytesPerSecond: tx,
    );
  });
  final cached = details ? null : sameHost;
  return ServerStatus(
    sampledAt: now,
    detailsAt: details ? now : cached?.detailsAt,
    uptime: uptime,
    cpuPercent: cpuPercent('cpu'),
    cores: [
      for (final id in rawCores) (id: id, cpuPercent: cpuPercent('cpu$id')),
    ],
    load1: _number(fields['load1']),
    load5: _number(fields['load5']),
    load15: _number(fields['load15']),
    memoryTotalBytes: memory,
    memoryUsedBytes: _used(memory, _bytes(fields['MemAvailable:'])),
    swapTotalBytes: swap,
    swapUsedBytes: _used(swap, _bytes(fields['SwapFree:'])),
    diskReadBytesPerSecond: read,
    diskWriteBytesPerSecond: write,
    downloadBytesPerSecond: down,
    uploadBytesPerSecond: upRate,
    interfaces: interfaces.toList(growable: false),
    tcpEstablished: cached?.tcpEstablished ?? _integer(fields['established']),
    tcpListening: cached?.tcpListening ?? _integer(fields['listening']),
    tcpTimeWait: cached?.tcpTimeWait ?? _integer(fields['timeWait']),
    os: cached?.os ?? fields['os'],
    kernel: cached?.kernel ?? fields['kernel'],
    architecture: cached?.architecture ?? fields['arch'],
    hostname: cached?.hostname ?? fields['host'],
    cpuModel: cached?.cpuModel ?? fields['model'],
    processes: cached?.processes ?? processes,
    fileSystems: cached?.fileSystems ?? fileSystems,
    temperatures: cached?.temperatures ?? temperatures,
    gpus: cached?.gpus ?? gpus,
    counters: counters,
  );
}
