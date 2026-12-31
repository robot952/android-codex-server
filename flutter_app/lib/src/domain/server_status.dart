import 'server_system.dart';

typedef ServerCore = ({int id, double? cpuPercent, double? mhz});

typedef StorageCounts = ({int disks, int volumes, int mounted, int idle});

/// Percent CPU per logical core, averaged over the lifetime of the process (ps).
typedef ServerProcess = ({
  int pid,
  String name,
  double cpuPercent,
  double memoryPercent,
});

typedef ServerFileSystem = ({
  String mount,
  String type,
  int totalBytes,
  int usedBytes,
});

typedef ServerNetworkInterface = ({
  String name,
  int? downloadBytesPerSecond,
  int? uploadBytesPerSecond,
  int receivedBytes,
  int sentBytes,
});

typedef ServerTemperature = ({String name, double celsius});
typedef ServerGpu = ({String name, double? busyPercent, double? memoryPercent});
typedef ServerGpuDetails = ({
  int? memoryUsedBytes,
  int? memoryTotalBytes,
  String? driver,
});

typedef ServerDisk = ({
  String name,
  String? bus,
  String? model,
  int? sizeBytes,
  int readBytes,
  int writeBytes,
  int? readBytesPerSecond,
  int? writeBytesPerSecond,
});

typedef ServerMount = ({
  String device,
  int? availableBytes,
  int? readBytesPerSecond,
  int? writeBytesPerSecond,
});

/// One page-local snapshot. Rates need two samples from the same SSH host.
class ServerStatus {
  const ServerStatus({
    required this.sampledAt,
    this.detailsAt,
    this.cpuPercent,
    this.cpuUserPercent,
    this.cpuSystemPercent,
    this.cpuIoWaitPercent,
    this.cpuIdlePercent,
    this.cpuOtherPercent,
    this.cpuMHz,
    this.physicalCoreCount,
    this.processCount,
    this.runningProcessCount,
    this.storageCounts,
    this.systemSummary = const ServerSystemSummary(),
    this.load1,
    this.load5,
    this.load15,
    this.memoryTotalBytes,
    this.memoryUsedBytes,
    this.memoryAvailableBytes,
    this.memoryFreeBytes,
    this.memoryCachedBytes,
    this.memoryBuffersBytes,
    this.swapFreeBytes,
    this.swapCachedBytes,
    this.swapTotalBytes,
    this.swapUsedBytes,
    this.diskReadBytesPerSecond,
    this.diskWriteBytesPerSecond,
    this.downloadBytesPerSecond,
    this.uploadBytesPerSecond,
    this.tcpEstablished,
    this.tcpListening,
    this.tcpTimeWait,
    this.socketCount,
    this.tcpFailures,
    this.defaultInterface,
    this.tcpStates = const {},
    this.interfaceAddresses = const {},
    this.disks = const [],
    this.mounts = const {},
    this.gpuDetails = const {},
    this.os,
    this.kernel,
    this.architecture,
    this.cpuModel,
    this.hostname,
    this.uptime,
    this.cores = const [],
    this.processes = const [],
    this.fileSystems = const [],
    this.interfaces = const [],
    this.temperatures = const [],
    this.gpus = const [],
    this.counters = const {},
  });

  final DateTime sampledAt;
  final DateTime? detailsAt;
  final double? cpuPercent, load1, load5, load15;
  final double? cpuUserPercent, cpuSystemPercent, cpuIoWaitPercent;
  final double? cpuIdlePercent, cpuOtherPercent, cpuMHz;
  final int? processCount, runningProcessCount, physicalCoreCount;
  final StorageCounts? storageCounts;
  final ServerSystemSummary systemSummary;
  final int? memoryTotalBytes, memoryUsedBytes, swapTotalBytes, swapUsedBytes;
  final int? memoryAvailableBytes, memoryFreeBytes, memoryCachedBytes;
  final int? memoryBuffersBytes, swapFreeBytes, swapCachedBytes;
  final int? diskReadBytesPerSecond, diskWriteBytesPerSecond;
  final int? downloadBytesPerSecond, uploadBytesPerSecond;
  final int? tcpEstablished, tcpListening, tcpTimeWait;
  final int? socketCount, tcpFailures;
  final String? defaultInterface;
  final Map<String, int> tcpStates;
  final Map<String, String> interfaceAddresses;
  final List<ServerDisk> disks;
  final Map<String, ServerMount> mounts;
  final Map<String, ServerGpuDetails> gpuDetails;
  final String? os, kernel, architecture, cpuModel, hostname;
  final Duration? uptime;
  final List<ServerCore> cores;
  final List<ServerProcess> processes;
  final List<ServerFileSystem> fileSystems;
  final List<ServerNetworkInterface> interfaces;
  final List<ServerTemperature> temperatures;
  final List<ServerGpu> gpus;

  /// Previous ticks/idle, disk sectors or interface bytes keyed by device.
  final Map<String, (int, int)> counters;

  double? get memoryPercent => _percent(memoryUsedBytes, memoryTotalBytes);
  double? get swapPercent => _percent(swapUsedBytes, swapTotalBytes);

  static double? _percent(int? used, int? total) =>
      used != null && total != null && total > 0 ? used * 100 / total : null;
}
