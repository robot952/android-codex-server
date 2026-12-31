enum ServerSystemKind { jobs, services, accounts }

/// Counts for the status page. A missing source is distinct from an empty one.
class ServerSystemSummary {
  const ServerSystemSummary({
    this.jobsEnabled,
    this.jobsTotal,
    this.servicesFailed,
    this.servicesRunning,
    this.servicesTotal,
    this.failedUnit,
    this.failedExitCode,
    this.admins,
    this.regular,
    this.system,
    this.groups,
  });

  final int? jobsEnabled, jobsTotal;
  final int? servicesFailed, servicesRunning, servicesTotal;
  final String? failedUnit;
  final int? failedExitCode;
  final int? admins, regular, system, groups;
}

typedef ServerJob = ({String name, String schedule, bool enabled, int line});

typedef ServerService = ({
  String name,
  String load,
  String active,
  String sub,
  int? exitCode,
});

/// Admin is an approximation based on UID zero and local sudo/wheel membership.
typedef ServerUser = ({
  String name,
  int uid,
  int gid,
  String home,
  String shell,
  bool admin,
  bool system,
});

/// Explicit group members. A user's primary group is available via its GID.
typedef ServerGroup = ({String name, int gid, List<String> members});

class ServerSystemSnapshot {
  const ServerSystemSnapshot({
    required this.kind,
    this.jobs = const [],
    this.services = const [],
    this.users = const [],
    this.groups = const [],
    this.truncated = false,
  });

  final ServerSystemKind kind;
  final List<ServerJob> jobs;
  final List<ServerService> services;
  final List<ServerUser> users;
  final List<ServerGroup> groups;
  final bool truncated;
}
