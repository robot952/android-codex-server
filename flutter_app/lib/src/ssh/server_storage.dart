import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../domain/server_storage.dart';
import 'server_connection_manager.dart';
import 'ssh_server_client.dart';

/// Only run while the storage route is visible. No serial numbers, UUIDs,
/// mount options, or arbitrary device metadata are requested.
const serverStorageScript = r'''
export LC_ALL=C
{
echo CODEX_STORAGE
fields=NAME,KNAME,PATH,PKNAME,TYPE,SIZE,MODEL,TRAN,ROTA,RO,FSTYPE,MOUNTPOINT
if rows=$(lsblk -Jb -e 1,7,11 -o "$fields,FSSIZE,FSUSED,FSAVAIL"); then
  echo BLOCKS
  printf '%s\n' "$rows"
elif rows=$(lsblk -Jb -e 1,7,11 -o "$fields"); then
  echo BASIC
  printf '%s\n' "$rows"
else
  echo PARTITIONS
  awk '
    FILENAME=="/proc/self/mountinfo" {
      for(i=7;i<NF;i++)if($i=="-"){fs[$3]=$(i+1);mount[$3]=$5;break}
      next
    }
    NF==4 && $1~/^[0-9]+$/ && $4!~/^(loop|z?ram|sr|fd)[0-9]+$/ {
      dev=$1":"$2
      path="/sys/class/block/"$4"/partition"
      kind=((getline x < path)>0)?"part":($4~/^(dm-|md)/?"volume":"disk")
      close(path)
      print $4"\t"kind"\t"$3"\t"fs[dev]"\t"mount[dev]
    }
  ' /proc/self/mountinfo /proc/partitions || echo UNAVAILABLE
fi
echo RAID
cat /proc/mdstat || echo UNAVAILABLE
echo ZFS
if [ -d /sys/module/zfs ] && command -v zpool >/dev/null; then
  zpool list -Hp -o name,size,alloc,free,health || echo UNAVAILABLE
else
  echo UNAVAILABLE
fi
echo TOOLS
for tool in lsblk smartctl fstrim mdadm lvs zpool zfs cryptsetup resize2fs xfs_growfs; do
  command -v "$tool" >/dev/null && echo "$tool"
done
if [ -d /run/systemd/system ]; then
  systemctl show -p LoadState -p ActiveState fstrim.timer |
    awk -F= '$1=="LoadState"{loaded=$2} $1=="ActiveState"{s=$2}
      END{if(loaded=="loaded" && s!="")print "trim",s}'
fi
echo END_STORAGE
} 2>/dev/null
''';

const _limit = 512 * 1024;
const _invalid = FormatException('未读到有效的 Linux 存储数据');
final _control = RegExp(r'[\x00-\x1f\x7f]');
final _toolName = RegExp(r'^[a-z][a-z_0-9]{0,31}$');
final _space = RegExp(r'\s+');

String? _text(Object? value) {
  if (value is! String) return null;
  final s = value.trim();
  if (s.isEmpty || s.length > 1024 || _control.hasMatch(s)) return null;
  return s;
}

int? _bytes(Object? value, {int unit = 1}) {
  final n = value is int ? value : int.tryParse(_text(value) ?? '', radix: 10);
  return n != null && n >= 0 && n <= 0x7fffffffffffffff ~/ unit
      ? n * unit
      : null;
}

bool? _flag(Object? value) => switch (value) {
  true || 1 || '1' || 'true' => true,
  false || 0 || '0' || 'false' => false,
  _ => null,
};

typedef _Row = Map<String, dynamic>;

List<dynamic> _blocks(String kind, List<String> lines) {
  if (kind == 'PARTITIONS') {
    if (lines.contains('UNAVAILABLE')) throw _invalid;
    return [
      for (final line in lines)
        if (line.split('\t') case [
          final name,
          final type,
          final size,
          final fs,
          final mount,
        ])
          {
            'name': name,
            'type': type,
            'size': _bytes(size, unit: 1024),
            'fstype': fs,
            'mountpoint': mount.replaceAll(r'\040', ' '),
          },
    ];
  }
  try {
    final data = jsonDecode(lines.join('\n'));
    if (data case {'blockdevices': final List rows}) return rows;
  } on FormatException {
    // Do not echo remote output (including the original JSON exception).
  }
  throw _invalid;
}

List<StorageDevice> _devices(List<dynamic> rows) {
  final result = <String, StorageDevice>{};
  var count = 0;

  // lsblk emits a tree. A mapped volume or array can appear underneath more
  // than one physical disk. Aggregate state on each branch but count it once.
  StorageDevice? visit(dynamic raw, int depth, String? parent, bool encrypted) {
    if (depth > 32 || ++count > 2048 || raw is! _Row) throw _invalid;
    final name = _text(raw['name']);
    final kind = _text(raw['type']);
    if (name == null || kind == null) throw _invalid;
    if (kind == 'loop' || kind == 'rom' || name.startsWith('zram')) return null;
    final fs = _text(raw['fstype']);
    final luks = encrypted || fs == 'crypto_LUKS' || kind == 'crypt';
    final children = <StorageDevice>[];
    if (raw['children'] != null && raw['children'] is! List) throw _invalid;
    if (raw['children'] case final List nested) {
      for (final row in nested) {
        final child = visit(row, depth + 1, name, luks);
        if (child != null) children.add(child);
      }
    }
    final mount = _text(raw['mountpoint']);
    final size = _bytes(raw['size']);
    final fsSize = _bytes(raw['fssize']);
    final ro = _flag(raw['ro']);
    final path = _text(raw['path']);
    final mounted = mount != null && mount.startsWith('/');
    final d = StorageDevice(
      name: name,
      type: kind,
      path: path,
      parent: parent ?? _text(raw['pkname']),
      model: _text(raw['model']),
      bus: _text(raw['tran'])?.toUpperCase(),
      fsType: fs,
      mount: mounted ? mount : null,
      sizeBytes: size,
      fsSizeBytes: fsSize,
      usedBytes: _bytes(raw['fsused']),
      availableBytes: _bytes(raw['fsavail']),
      rotational: _flag(raw['rota']),
      readOnly: ro,
      mounted: mounted || children.any((c) => c.mounted),
      idle:
          raw.containsKey('mountpoint') &&
          raw['mountpoint'] == null &&
          children.isEmpty &&
          raw.containsKey('fstype') &&
          raw['fstype'] == null &&
          ro == false &&
          (size ?? 0) > 0 &&
          (kind == 'disk' || kind == 'part'),
      encrypted: luks,
      // Allow for filesystem metadata and rounding. This is a candidate for
      // inspection, not a guarantee of successful online growth.
      expandable:
          mounted &&
          ro == false &&
          const {'ext3', 'ext4', 'xfs'}.contains(fs) &&
          size != null &&
          fsSize != null &&
          fsSize > 0 &&
          size - fsSize >= 256 * 1024 * 1024 &&
          fsSize <= .9 * size,
      system: const {
        '/',
        '/boot',
        '/boot/efi',
        '/usr',
        '/var',
        '[SWAP]',
      }.contains(mount),
      partitionCount: children.where((c) => c.type == 'part').length,
    );
    result[_text(raw['kname']) ?? d.path] = d;
    return d;
  }

  for (final row in rows) {
    visit(row, 0, null, false);
  }
  return result.values.toList(growable: false);
}

List<StorageArray>? _arrays(List<String> lines) {
  if (lines.contains('UNAVAILABLE')) return null;
  final header = RegExp(r'^(\S+)\s*:\s+(active|inactive)\s+(.+)$');
  final member = RegExp(r'^(\S+)\[\d+\]');
  final blocks = RegExp(r'^(\d+) blocks\b');
  final state = RegExp(r'\[([U_]+)\]');
  final result = <StorageArray>[];
  for (var i = 0; i < lines.length; i++) {
    final match = header.firstMatch(lines[i]);
    if (match == null) continue;
    final fields = match[3]!.split(_space);
    final status = match[2]!;
    final members = [
      for (final f in fields)
        if (member.firstMatch(f) case final m?) m[1]!,
    ];
    final level = fields
        .where((v) => v.startsWith('raid') || v == 'linear' || v == 'multipath')
        .firstOrNull;
    final details = <String>[];
    int? size;
    bool degraded =
        status == 'inactive' || fields.any((f) => f.endsWith('(F)'));
    while (i + 1 < lines.length && lines[i + 1].startsWith(_space)) {
      final line = lines[++i].trim();
      final amount = blocks.firstMatch(line);
      if (amount != null) size = _bytes(amount[1], unit: 1024);
      final flags = state.firstMatch(line)?[1];
      if (flags != null) {
        degraded |= flags.contains('_');
        details.add('[$flags]');
      }
      if (line.contains(' = ')) details.add(line);
    }
    result.add(
      StorageArray(
        name: match[1]!,
        level: level ?? 'md',
        state: status,
        members: members,
        sizeBytes: size,
        detail: details.isEmpty ? null : details.join(' · '),
        degraded: degraded,
      ),
    );
  }
  return result;
}

List<StoragePool>? _pools(List<String> lines) {
  final pools = <StoragePool>[];
  for (final line in lines) {
    if (line.trim().isEmpty) continue;
    final fields = line.trim().split(_space);
    if (fields.length != 5) return null;
    pools.add(
      StoragePool(
        name: fields[0],
        sizeBytes: _bytes(fields[1]),
        usedBytes: _bytes(fields[2]),
        availableBytes: _bytes(fields[3]),
        health: fields[4],
      ),
    );
  }
  return pools;
}

ServerStorageSnapshot parseServerStorage(String output) {
  if (output.length > _limit) throw _invalid;
  final lines = output.split(RegExp(r'\r?\n'));
  final begin = lines.lastIndexOf('CODEX_STORAGE');
  final md = lines.indexOf('RAID', begin + 1);
  final zfs = lines.indexOf('ZFS', md + 1);
  final tools = lines.indexOf('TOOLS', zfs + 1);
  final end = lines.indexOf('END_STORAGE', tools + 1);
  if (begin < 0 || md < begin + 2 || zfs < 0 || tools < 0 || end < 0) {
    throw _invalid;
  }
  final kind = lines[begin + 1];
  if (!const {'BLOCKS', 'BASIC', 'PARTITIONS'}.contains(kind)) throw _invalid;
  final rows = _blocks(kind, lines.sublist(begin + 2, md));
  final commands = lines.sublist(tools + 1, end);
  final trim = commands.where((s) => s.startsWith('trim ')).firstOrNull;
  return ServerStorageSnapshot(
    devices: _devices(rows),
    raid: _arrays(lines.sublist(md + 1, zfs)),
    zfs: _pools(lines.sublist(zfs + 1, tools)),
    tools: commands.where(_toolName.hasMatch).toList(),
    trimTimer: _text(trim?.substring(5)),
    limited: kind != 'BLOCKS',
  );
}

Future<ServerStorageSnapshot> readServerStorage(
  ServerConnectionLease lease,
) async {
  final run = switch (lease.client) {
    RemoteServerScriptClient c => c.runShellScript,
    final c => c.run,
  };
  final result = await run(
    serverStorageScript,
    timeout: const Duration(seconds: 12),
    maxOutputBytes: _limit,
  );
  if (result.length > 128 * 1024) return compute(parseServerStorage, result);
  return parseServerStorage(result);
}
