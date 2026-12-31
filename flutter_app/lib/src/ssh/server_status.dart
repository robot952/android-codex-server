import 'package:collection/collection.dart';

import '../domain/server_status.dart';
import '../domain/server_system.dart';
import 'server_system.dart';

// Read MHz once per sample, falling back to cpufreq (kHz) only for missing
// logical CPUs. The optional fourth cpuN field travels with the tick counters.
// Device-mapper, partitions and loop devices
// must not be added to the physical disk counters a second time.
const _live = r'''
export LC_ALL=C
{
echo CODEX_STATUS
awk '
BEGIN {
  while((getline < "/proc/cpuinfo")>0){
    if(/^processor/){if(++i>256)break;k="cpu"$NF}
    if(/^cpu MHz/)mhz[k]=$NF+0
  }
}
NR==1 {print "up",$1}
NR==2 {print "load",$1,$2,$3}
/^cpu[0-9]* / && ++n<=257 {
  f=mhz[$1]
  if(f<=0 && $1!="cpu"){
    p="/sys/devices/system/cpu/"$1"/cpufreq/scaling_cur_freq"
    if((getline v<p)>0)f=v/1000
    close(p)
  }
  printf "%s %.0f %.0f%s\n",$1,$2+$3+$4+$5+$6+$7+$8+$9,$5+$6,(f>0?" "f:"")
  if($1=="cpu")printf "ticks %.0f %s %s %s\n",$2+$3,$4,$5,$6
}
/^(MemTotal|MemAvailable|MemFree|Buffers|Cached|SwapTotal|SwapFree|SwapCached):/ {print $1,$2}
' /proc/uptime /proc/loadavg /proc/stat /proc/meminfo
awk '$3!~/^(loop|ram|zram|sr|fd)/ && ++n<=128 {print "disk",$3,$6,$10}' /proc/diskstats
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
awk -F': ' '
  /^(model name|Hardware)[ \t]*:/ && !model++ {print "model",$2}
  /^physical id/ {socket=$2}
  /^core id/ && !seen[socket,$2]++ {cores++}
  END {if(cores)print "cores",cores}
' /proc/cpuinfo
ps -eo pid=,pcpu=,pmem=,state=,comm= --sort=-pcpu | awk '
  $4=="R" {r++}
  NR<=5 {pid=$1;c=$2;m=$3;$1=$2=$3=$4="";print "ps",pid,c,m,substr($0,5)}
  END {if(NR)print "procs",NR,r+0}'
lsblk -nbr -e 1,7,11 -o KNAME,TYPE,SIZE,TRAN,PKNAME,FSTYPE,MOUNTPOINT,RO,MODEL | awk -F"[ ]" '
  NF>=8 && $1!~/^(loop|ram|zram|sr|fd)/ && $2!="rom" {
    if($5!="") parent[$5]=1
    if(seen[$1]++) next
    if($2=="disk"){
      if(++d<=64) print "drive",$1,$3,$4,substr($9,1,100)
    }else v++
    if($7~/^\//) m++
    if(($2=="disk" || $2=="part") && $3>0 && $6=="" && $7=="" && $8=="0") empty[$1]=1
  }
  END {
    for (i in empty) if(!parent[i]) idle++
    if (d+v>0) print "storage",d+0,v+0,m+0,idle+0
  }'
df -lPTk | awk 'NR>1 && $2!~/^(tmpfs|devtmpfs|squashfs|efivarfs|ramfs)$/ &&
  $3>0 && length($0)<480 && ++n<=24' |
while read -r dev fs total used avail percent mount; do
  case "$dev" in
    /dev/mapper/*|/dev/disk/*|/dev/root) dev=$(readlink -f "$dev" || printf '%s' "$dev");;
  esac
  printf 'mount %s %s %s %s %s %s\n' "$dev" "$fs" "$total" "$used" "$avail" "$mount"
done
ip -o address show scope global | awk '
  $3~/^inet6?$/ && ++n<=64 {sub(/@.*/,"",$2);print "ip",$2,$4}'
awk '$1=="sockets:" {print "sockets",$3}' /proc/net/sockstat
awk '$1=="Tcp:" {if(k){print "failed",$k;exit}
  for(i=2;i<=NF;i++)if($i=="AttemptFails")k=i}' /proc/net/snmp
cat /proc/net/tcp /proc/net/tcp6 | awk '
  $1=="sl"{seen=1;next} {states[$4]++}
  END{if(seen){print "tcp",states["01"]+0,states["0A"]+0,states["06"]+0
    for(s in states)if(states[s]>0)print "state",s,states[s]}}'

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
  driver=$(readlink "$d/driver") && printf 'driver %s %s\n' "${card##*/}" "${driver##*/}"
  n=$((n+1)); [ "$n" -lt 8 ] || break
done
''';

const _end = r'''
echo CODEX_STATUS_END
} 2>/dev/null
''';

const serverStatusScript = '$_live$_details$serverSystemSummaryScript$_end';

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

// Kernel tcp_states.h state numbers are emitted in hexadecimal by procfs.
const _tcpLabels = {
  '01': 'ESTAB',
  '02': 'SYN_SENT',
  '03': 'SYN_RECV',
  '04': 'FIN_WAIT1',
  '05': 'FIN_WAIT2',
  '06': 'TIME_WAIT',
  '07': 'CLOSE',
  '08': 'CLOSE_WAIT',
  '09': 'LAST_ACK',
  '0A': 'LISTEN',
  '0B': 'CLOSING',
  '0C': 'NEW_SYN_RECV',
};

// Also keep counters for partitions and mapped devices, but only add whole
// drives to the main chart. A partition can sit on an already-counted drive.
final _wholeDrive = RegExp(
  r'^((sd|vd|hd|xvd)[a-z]+|nvme[0-9]+n[0-9]+|mmcblk[0-9]+)$',
);

String? _driveField(String value) {
  final text = value.replaceAll(r'\x20', ' ').trim();
  return text.isNotEmpty ? text : null;
}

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
  final mounts = <String, ServerMount>{};
  final drives = <String, ({String? model, String? bus, int? sizeBytes})>{};
  final addresses = <String, String>{};
  final states = <String, int>{};
  final gpuDetails = <String, ServerGpuDetails>{};
  final temperatures = <ServerTemperature>[];
  final gpus = <ServerGpu>[];
  final rawCores = <int, double?>{};
  final networks = <String>[];
  final disks = <String>[];
  var diskCount = 0;
  StorageCounts? storage;
  var summary = const ServerSystemSummary();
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
      case ['system', ...]:
        summary = parseServerSystemSummary(line);
      case ['storage', final d, final v, final m, final i]:
        final disks = _integer(d), volumes = _integer(v);
        final mounted = _integer(m), idle = _integer(i);
        if (disks != null &&
            volumes != null &&
            mounted != null &&
            idle != null &&
            disks <= 65536 &&
            volumes <= 65536 &&
            mounted + idle <= disks + volumes) {
          storage = (
            disks: disks,
            volumes: volumes,
            mounted: mounted,
            idle: idle,
          );
        }
      case ['load', final a, final b, final c]:
        fields.addAll({'load1': a, 'load5': b, 'load15': c});
      case ['tcp', final a, final b, final c]:
        fields.addAll({'established': a, 'listening': b, 'timeWait': c});
      case ['ticks', final u, final s, final i, final w]:
        final user = _integer(u);
        final system = _integer(s);
        final idle = _integer(i);
        final wait = _integer(w);
        if (user == null || system == null || idle == null || wait == null) {
          continue;
        }
        counters['activeTicks'] = (user, system);
        counters['idleTicks'] = (idle, wait);
      case ['procs', final total, final running]:
        fields.addAll({'processCount': total, 'running': running});
      case ['state', final code, final count]:
        final label = _tcpLabels[code];
        final value = _integer(count);
        if (label != null && value != null && value > 0) states[label] = value;
      case ['ip', final name, final addr]:
        if (name.isEmpty ||
            name.length > 64 ||
            addr.length > 64 ||
            !RegExp(r'^[0-9a-fA-F:.]+/[0-9]{1,3}$').hasMatch(addr)) {
          continue;
        }
        final prior = addresses[name];
        if (prior == null && addresses.length < 32) {
          addresses[name] = addr;
        } else if (prior != null && prior.length < 128) {
          addresses[name] = '$prior, $addr';
        }
      case ['drive', final name, final size, final bus, ...final rest]:
        if (drives.length >= 64 || !_wholeDrive.hasMatch(name)) continue;
        drives[name] = (
          model: _driveField(rest.join(' ')),
          bus: _driveField(bus)?.toUpperCase(),
          sizeBytes: _integer(size),
        );
      case [final key, final a, final b, ...]
          when cpuKey.hasMatch(key) && row.length <= 4:
        final total = _integer(a);
        final idle = _integer(b);
        if (total == null || idle == null || idle > total) continue;
        if (key != 'cpu') {
          final id = int.parse(key.substring(3));
          if (rawCores.length >= 256 || rawCores.containsKey(id)) continue;
          final mhz = row.length == 4 ? _number(row.last) : null;
          rawCores[id] = mhz != null && mhz > 0 && mhz <= 100000 ? mhz : null;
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
          if (diskCount++ >= 128 ||
              incoming > 0x3fffffffffffff ||
              outgoing > 0x3fffffffffffff) {
            continue;
          }
          if (disks.length < 64 && _wholeDrive.hasMatch(name)) disks.add(name);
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
      case ['fs' || 'mount', ...]:
        final isMount = row.first == 'mount';
        if (row.length < (isMount ? 7 : 5)) continue;
        final type = row[isMount ? 2 : 1];
        final t = row[isMount ? 3 : 2];
        final u = row[isMount ? 4 : 3];
        final total = _bytes(t);
        final used = _bytes(u);
        final mount = row.skip(isMount ? 6 : 4).join(' ');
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
        if (isMount) {
          final free = _bytes(row[5]);
          mounts[mount] = (
            device: row[1],
            availableBytes: free != null && free <= total ? free : null,
            readBytesPerSecond: null,
            writeBytesPerSecond: null,
          );
        }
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
        if (busy == null ||
            busy > 100 ||
            gpus.length >= 8 ||
            (total != null && used != null && used > total)) {
          continue;
        }
        gpuDetails[name] = (
          memoryUsedBytes: used,
          memoryTotalBytes: total,
          driver: null,
        );
        gpus.add((
          name: name,
          busyPercent: busy,
          memoryPercent:
              total != null && total > 0 && used != null && used <= total
              ? used * 100 / total
              : null,
        ));
      case ['driver', final name, final driver]:
        final info = gpuDetails[name];
        if (info != null) {
          gpuDetails[name] = (
            memoryUsedBytes: info.memoryUsedBytes,
            memoryTotalBytes: info.memoryTotalBytes,
            driver: driver,
          );
        }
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
  final totalTicks = delta('cpu');
  final activeTicks = delta('activeTicks');
  final idleTicks = delta('idleTicks');
  double? user, system, wait, idle, other;
  if (totalTicks != null &&
      totalTicks.$1 > 0 &&
      activeTicks != null &&
      idleTicks != null &&
      idleTicks.$1 + idleTicks.$2 == totalTicks.$2 &&
      activeTicks.$1 + activeTicks.$2 <= totalTicks.$1 - totalTicks.$2) {
    double share(int value) => value * 100 / totalTicks.$1;
    user = share(activeTicks.$1);
    system = share(activeTicks.$2);
    idle = share(idleTicks.$1);
    wait = share(idleTicks.$2);
    other = share(
      totalTicks.$1 - totalTicks.$2 - activeTicks.$1 - activeTicks.$2,
    );
  }
  final cached = details ? null : sameHost;
  final readings = rawCores.values.nonNulls;
  var cpuMHz = _number(fields['mhz']);
  if (readings.isNotEmpty) {
    cpuMHz = readings.average;
  } else if (cached != null && cached.cores.every((c) => c.mhz == null)) {
    // Legacy samples supplied only a whole-host average on slow refreshes.
    cpuMHz ??= cached.cpuMHz;
  }
  for (final d in cached?.disks ?? const <ServerDisk>[]) {
    drives[d.name] = (model: d.model, bus: d.bus, sizeBytes: d.sizeBytes);
  }
  final devices = disks.map((name) {
    final info = drives[name];
    final sectors = counters['disk $name']!;
    final (rx, tx) = rate('disk', [name]);
    return (
      name: name,
      bus: info?.bus,
      model: info?.model,
      sizeBytes: info?.sizeBytes,
      readBytes: sectors.$1 * 512,
      writeBytes: sectors.$2 * 512,
      readBytesPerSecond: rx,
      writeBytesPerSecond: tx,
    );
  });
  final linkedMounts = (cached?.mounts ?? mounts).map((path, m) {
    final (rx, tx) = rate('disk', [m.device.split('/').last]);
    return MapEntry(path, (
      device: m.device,
      availableBytes: m.availableBytes,
      readBytesPerSecond: rx,
      writeBytesPerSecond: tx,
    ));
  });
  final processCount = cached?.processCount ?? _integer(fields['processCount']);
  final running = cached?.runningProcessCount ?? _integer(fields['running']);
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
  return ServerStatus(
    sampledAt: now,
    detailsAt: details ? now : cached?.detailsAt,
    uptime: uptime,
    cpuPercent: cpuPercent('cpu'),
    cpuUserPercent: user,
    cpuSystemPercent: system,
    cpuIdlePercent: idle,
    cpuIoWaitPercent: wait,
    cpuOtherPercent: other,
    cpuMHz: cpuMHz,
    physicalCoreCount: cached?.physicalCoreCount ?? _integer(fields['cores']),
    cores: [
      for (final entry in rawCores.entries)
        (
          id: entry.key,
          cpuPercent: cpuPercent('cpu${entry.key}'),
          mhz: entry.value,
        ),
    ],
    load1: _number(fields['load1']),
    load5: _number(fields['load5']),
    load15: _number(fields['load15']),
    memoryTotalBytes: memory,
    memoryUsedBytes: _used(memory, _bytes(fields['MemAvailable:'])),
    memoryAvailableBytes: _bytes(fields['MemAvailable:']),
    memoryFreeBytes: _bytes(fields['MemFree:']),
    memoryCachedBytes: _bytes(fields['Cached:']),
    memoryBuffersBytes: _bytes(fields['Buffers:']),
    swapFreeBytes: _bytes(fields['SwapFree:']),
    swapCachedBytes: _bytes(fields['SwapCached:']),
    swapTotalBytes: swap,
    swapUsedBytes: _used(swap, _bytes(fields['SwapFree:'])),
    diskReadBytesPerSecond: read,
    diskWriteBytesPerSecond: write,
    downloadBytesPerSecond: down,
    uploadBytesPerSecond: upRate,
    interfaces: interfaces.toList(growable: false),
    defaultInterface: primary,
    interfaceAddresses: cached?.interfaceAddresses ?? addresses,
    disks: devices.toList(growable: false),
    mounts: linkedMounts,
    tcpStates: cached?.tcpStates ?? states,
    socketCount: cached?.socketCount ?? _integer(fields['sockets']),
    tcpFailures: cached?.tcpFailures ?? _integer(fields['failed']),
    tcpEstablished: cached?.tcpEstablished ?? _integer(fields['established']),
    tcpListening: cached?.tcpListening ?? _integer(fields['listening']),
    tcpTimeWait: cached?.tcpTimeWait ?? _integer(fields['timeWait']),
    os: cached?.os ?? fields['os'],
    kernel: cached?.kernel ?? fields['kernel'],
    architecture: cached?.architecture ?? fields['arch'],
    hostname: cached?.hostname ?? fields['host'],
    cpuModel: cached?.cpuModel ?? fields['model'],
    processes: cached?.processes ?? processes,
    processCount: processCount,
    storageCounts: cached?.storageCounts ?? storage,
    systemSummary: cached?.systemSummary ?? summary,
    runningProcessCount:
        running != null && processCount != null && running <= processCount
        ? running
        : null,
    fileSystems: cached?.fileSystems ?? fileSystems,
    temperatures: cached?.temperatures ?? temperatures,
    gpus: cached?.gpus ?? gpus,
    gpuDetails: cached?.gpuDetails ?? gpuDetails,
    counters: counters,
  );
}
