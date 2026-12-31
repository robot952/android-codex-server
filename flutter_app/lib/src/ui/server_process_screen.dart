import 'package:flutter/material.dart';

import '../domain/models.dart';
import '../domain/server_process.dart';
import '../ssh/server_process.dart';
import 'server_detail_screen.dart';
import 'server_process_view.dart';

class ServerProcessScreen extends StatelessWidget {
  const ServerProcessScreen({super.key, required this.profile});

  final ServerProfile profile;

  @override
  Widget build(
    BuildContext context,
  ) => ServerDetailScreen<ServerProcessSnapshot>(
    profile: profile,
    title: '进程',
    read: (lease, previous) => readServerProcesses(lease, previous: previous),
    builder: (context, page) => ServerProcessView(
      hostName: profile.name,
      snapshot: page.snapshot,
      error: page.error,
      loading: page.loading,
      intervalSeconds: page.intervalSeconds,
      onIntervalChanged: page.setInterval,
      onRefresh: page.refresh,
      onSignal: (target, signal) => page.runAction(
        accepts: (snapshot) =>
            target.canSignal && snapshot.processes.contains(target),
        send: (lease) async {
          final result = await sendProcessSignal(lease, target, signal);
          return switch (result) {
            ProcessSignalResult.sent =>
              '已向 ${target.name} (${target.pid}) 发送 SIG${signal.name.toUpperCase()}',
            ProcessSignalResult.stale => '该进程已退出或 PID 已被复用，未发送信号。',
            ProcessSignalResult.denied => '当前 SSH 用户无权操作该进程。',
            ProcessSignalResult.failed => '未能确认发送结果，请检查进程状态。',
          };
        },
      ),
      onBack: () => Navigator.pop(context),
    ),
  );
}
