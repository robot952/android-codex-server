enum ProcessSignal { term, kill, hup, stop, cont }

class ServerProcessSnapshot {
  const ServerProcessSnapshot({
    required this.processes,
    required this.uptime,
    this.load1,
    this.load5,
    this.load15,
    this.truncated = false,
  });
  final List<ServerProcessInfo> processes;
  final double uptime;
  final double? load1, load5, load15;
  final bool truncated;
}

/// Ephemeral display data. Only the numeric identity is used for actions.
class ServerProcessInfo {
  const ServerProcessInfo({
    required this.pid,
    required this.name,
    required this.user,
    required this.command,
    this.startTicks,
    this.ppid,
    this.rssBytes,
    this.virtualBytes,
    this.nice,
    this.threads,
    this.readBytes,
    this.writeBytes,
    this.readBytesPerSecond,
    this.writeBytesPerSecond,
    this.cpuPercent,
    this.memoryPercent,
    this.tty,
    this.state,
    this.cpuTime,
    this.elapsed,
    this.kernel = false,
  });

  final int pid;
  final String name, user, command;
  final int? startTicks, ppid, rssBytes, virtualBytes, nice, threads;
  final int? readBytes, writeBytes, readBytesPerSecond, writeBytesPerSecond;
  final double? cpuPercent, memoryPercent;
  final String? tty, state, cpuTime, elapsed;
  final bool kernel;

  bool get canSignal =>
      pid > 1 &&
      pid <= 4194304 &&
      (startTicks ?? 0) > 0 &&
      !kernel &&
      !(state?.startsWith('Z') ?? false);
}
