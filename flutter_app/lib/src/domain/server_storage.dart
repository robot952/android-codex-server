/// A single, page-local survey. An unavailable provider is distinct from a
/// provider that successfully reported zero arrays or pools.
class ServerStorageSnapshot {
  const ServerStorageSnapshot({
    this.devices = const [],
    this.raid,
    this.zfs,
    this.tools = const [],
    this.trimTimer,
    this.limited = false,
  });

  final List<StorageDevice> devices;
  final List<StorageArray>? raid;
  final List<StoragePool>? zfs;
  final List<String> tools;
  final String? trimTimer;
  final bool limited;

  List<StorageDevice> get disks => devices.where((d) => d.isDisk).toList();
  List<StorageDevice> get volumes => devices.where((d) => !d.isDisk).toList();
  int get mountedCount => devices.where((d) => d.mount != null).length;
  int get idleCount => devices.where((d) => d.idle).length;

  int? get totalBytes {
    final physical = disks;
    if (physical.isEmpty || physical.any((d) => d.sizeBytes == null)) {
      return null;
    }
    return physical.fold<int>(0, (sum, d) => sum + d.sizeBytes!);
  }
}

class StorageDevice {
  const StorageDevice({
    required this.name,
    required this.type,
    this._path,
    this.parent,
    this.model,
    this.bus,
    this.fsType,
    this.mount,
    this.sizeBytes,
    this.fsSizeBytes,
    this.usedBytes,
    this.availableBytes,
    this.rotational,
    this.readOnly,
    this.mounted = false,
    this.idle = false,
    this.encrypted = false,
    this.expandable = false,
    this.system = false,
    this.partitionCount = 0,
  });

  final String name, type;
  final String? _path, parent, model, bus, fsType, mount;
  final int? sizeBytes, fsSizeBytes, usedBytes, availableBytes;
  final bool? rotational, readOnly;
  final bool mounted, idle, encrypted, expandable, system;
  final int partitionCount;

  String get path => _path ?? '/dev/$name';
  bool get isDisk => type == 'disk';
}

class StorageArray {
  const StorageArray({
    required this.name,
    required this.level,
    required this.state,
    this.members = const [],
    this.sizeBytes,
    this.detail,
    this.degraded = false,
  });

  final String name, level, state;
  final List<String> members;
  final int? sizeBytes;
  final String? detail;
  final bool degraded;
}

class StoragePool {
  const StoragePool({
    required this.name,
    required this.health,
    this.sizeBytes,
    this.usedBytes,
    this.availableBytes,
  });

  final String name, health;
  final int? sizeBytes, usedBytes, availableBytes;
}
