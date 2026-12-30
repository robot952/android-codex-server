typedef ServerCore = ({int id, double? cpuPercent});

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

/// One page-local snapshot. Rates need two samples from the same SSH host.
class ServerStatus {
  const ServerStatus({
    required this.sampledAt,
    this.detailsAt,
    this.cpuPercent,
    this.load1,
    this.load5,
    this.load15,
    this.memoryTotalBytes,
    this.memoryUsedBytes,
    this.swapTotalBytes,
    this.swapUsedBytes,
    this.diskReadBytesPerSecond,
    this.diskWriteBytesPerSecond,
    this.downloadBytesPerSecond,
    this.uploadBytesPerSecond,
    this.tcpEstablished,
    this.tcpListening,
    this.tcpTimeWait,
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
  final int? memoryTotalBytes, memoryUsedBytes, swapTotalBytes, swapUsedBytes;
  final int? diskReadBytesPerSecond, diskWriteBytesPerSecond;
  final int? downloadBytesPerSecond, uploadBytesPerSecond;
  final int? tcpEstablished, tcpListening, tcpTimeWait;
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
