import 'package:flutter/material.dart';

import '../domain/server_status.dart';
import 'server_status_charts.dart';
import 'theme.dart';

String _percent(double? value) =>
    value == null ? '—' : '${value.toStringAsFixed(1)}%';

Iterable<Widget> serverStatusSections(
  BuildContext context,
  ServerStatus s, {
  required VoidCallback onProcesses,
}) sync* {
  final text = Theme.of(context).textTheme;
  if (s.cores.isNotEmpty) {
    yield _Section(
      'CPU 核心',
      caption: [
        '${s.cores.length} 个逻辑核心',
        if (s.cpuMHz != null) '${(s.cpuMHz! / 1000).toStringAsFixed(2)} GHz',
      ].join(' · '),
      child: _Grid(
        minWidth: 72,
        children: [
          for (final core in s.cores)
            DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(9),
                color: Color.alphaBlend(
                  codexBlue.withValues(alpha: (core.cpuPercent ?? 0) * .005),
                  codexRaised,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(5, 10, 5, 10),
                child: _Fit(
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'C${core.id}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        core.cpuPercent == null
                            ? '—'
                            : '${core.cpuPercent!.round()}%',
                        style: Theme.of(context).textTheme.labelMedium,
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // A missing or restricted ps summary must not hide the process browser.
  yield _Section(
    '进程',
    onTap: onProcesses,
    caption: [
      if (s.processCount != null) '${s.processCount} 个进程',
      if (s.runningProcessCount != null) '${s.runningProcessCount} 运行中',
      if (s.load1 != null) '负载 ${s.load1!.toStringAsFixed(2)}',
    ].join(' · '),
    child: s.processes.isEmpty
        ? Text('查看全部进程', style: text.bodySmall)
        : _ProcessTable(s.processes),
  );

  if (s.fileSystems.isNotEmpty || s.disks.isNotEmpty) {
    yield _Section(
      '文件系统',
      caption: [
        if (s.fileSystems.isNotEmpty) '${s.fileSystems.length} 个挂载点',
        if (s.disks.isNotEmpty) '${s.disks.length} 个设备',
      ].join(' · '),
      child: Column(
        spacing: 8,
        children: [
          for (final fs in s.fileSystems) _MountRow(fs, s.mounts[fs.mount]),
          if (s.disks.isNotEmpty) ...[
            const _Columns('磁盘设备', '容量', '总线', header: true),
            for (final disk in s.disks)
              _DeviceRow(
                id: 'disk-${disk.name}',
                title: _Columns(
                  disk.name,
                  formatStatusBytes(disk.sizeBytes),
                  disk.bus?.toUpperCase() ?? '—',
                ),
                facts: {
                  '设备': '/dev/${disk.name}',
                  if (disk.model != null) '型号': disk.model!,
                  '读取速度': formatStatusRate(disk.readBytesPerSecond),
                  '写入速度': formatStatusRate(disk.writeBytesPerSecond),
                  '累计读取': formatStatusBytes(disk.readBytes),
                  '累计写入': formatStatusBytes(disk.writeBytes),
                },
              ),
          ],
        ],
      ),
    );
  }

  final tcp = <String, int>{
    if (s.tcpEstablished != null) 'ESTAB': s.tcpEstablished!,
    if (s.tcpListening != null) 'LISTEN': s.tcpListening!,
    if (s.tcpTimeWait != null) 'TIME_WAIT': s.tcpTimeWait!,
    ...s.tcpStates,
  }..removeWhere((_, count) => count == 0);
  if (s.interfaces.isNotEmpty ||
      tcp.isNotEmpty ||
      s.socketCount != null ||
      s.tcpFailures != null) {
    yield _Section(
      '网络接口与 TCP',
      caption: s.interfaces.isEmpty ? null : '${s.interfaces.length} 个接口',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          if (s.interfaces.isNotEmpty)
            const _Columns('网卡', '接收 / 发送', '累计', header: true),
          for (final nic in s.interfaces)
            _DeviceRow(
              id: 'nic-${nic.name}',
              title: _Columns(
                nic.name,
                '↓ ${formatStatusRate(nic.downloadBytesPerSecond)}',
                '↓ ${formatStatusBytes(nic.receivedBytes)}',
                secondary: [
                  s.interfaceAddresses[nic.name]?.split(',').first ?? '',
                  '↑ ${formatStatusRate(nic.uploadBytesPerSecond)}',
                  '↑ ${formatStatusBytes(nic.sentBytes)}',
                ],
                highlight: nic.name == s.defaultInterface,
              ),
              facts: {
                '接口': nic.name,
                if (s.interfaceAddresses[nic.name] case final addresses?)
                  '地址': addresses.replaceAll(',', '\n'),
                if (s.defaultInterface != null)
                  '默认路由': nic.name == s.defaultInterface ? '是' : '否',
                '累计接收': '${nic.receivedBytes} B',
                '累计发送': '${nic.sentBytes} B',
              },
            ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final entry in tcp.entries)
                _Badge(
                  '${entry.key} ${entry.value}',
                  color: switch (entry.key) {
                    'ESTAB' => codexGreen,
                    'CLOSE_WAIT' || 'LAST_ACK' || 'SYN_RECV' => codexAmber,
                    _ => codexMuted,
                  },
                ),
              if (s.socketCount != null) _Badge('套接字 ${s.socketCount}'),
              if (s.tcpFailures != null)
                _Badge(
                  '累计失败 ${s.tcpFailures}',
                  color: s.tcpFailures! > 0 ? codexAmber : codexMuted,
                ),
            ],
          ),
        ],
      ),
    );
  }

  if (s.temperatures.isNotEmpty) {
    final hottest = s.temperatures.reduce(
      (a, b) => a.celsius >= b.celsius ? a : b,
    );
    yield _Section(
      '温度传感器',
      caption:
          '${s.temperatures.length} 个读数 · 最高 ${hottest.celsius.toStringAsFixed(1)} °C',
      child: _Grid(
        minWidth: 128,
        children: [
          for (final t in s.temperatures)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: codexRaised,
                borderRadius: BorderRadius.circular(11),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(t.name, style: text.bodySmall),
                  const SizedBox(height: 3),
                  _Fit(
                    Text(
                      '${t.celsius.toStringAsFixed(1)} °C',
                      style: text.titleLarge?.copyWith(
                        color: t == hottest ? codexAmber : codexText,
                      ),
                    ),
                    alignment: Alignment.centerLeft,
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  if (s.gpus.isNotEmpty) {
    yield _Section(
      'GPU',
      caption: '${s.gpus.length} 个设备',
      child: Column(
        spacing: 8,
        children: [
          for (final gpu in s.gpus)
            _Usage(
              title: [
                gpu.name,
                ?s.gpuDetails[gpu.name]?.driver,
                '使用率',
              ].join(' · '),
              percent: gpu.busyPercent,
              subtitle: [
                if (gpu.memoryPercent != null)
                  '显存 ${_percent(gpu.memoryPercent)}',
                if (s.gpuDetails[gpu.name]?.memoryTotalBytes case final total?
                    when total > 0)
                  '${formatStatusBytes(s.gpuDetails[gpu.name]?.memoryUsedBytes)} / ${formatStatusBytes(total)}',
              ].join(' · '),
              color: codexGreen,
            ),
        ],
      ),
    );
  }

  final up = s.uptime;
  final hardware = <String, String>{
    '主机名': ?s.hostname,
    '系统': ?s.os,
    '内核': ?s.kernel,
    '架构': ?s.architecture,
    '处理器': ?s.cpuModel,
    if (s.physicalCoreCount != null || s.cores.isNotEmpty)
      '核心': [
        if (s.physicalCoreCount != null) '${s.physicalCoreCount} 核',
        if (s.cores.isNotEmpty) '${s.cores.length} 线程',
      ].join(' · '),
    if (up != null)
      '运行时间': '${up.inDays} 天 ${up.inHours % 24} 时 ${up.inMinutes % 60} 分',
    if (s.load1 != null)
      '负载 (1/5/15 分钟)': [
        s.load1,
        s.load5,
        s.load15,
      ].map((v) => v?.toStringAsFixed(2) ?? '—').join(' / '),
    if (s.memoryTotalBytes != null) '内存': formatStatusBytes(s.memoryTotalBytes),
    if (s.swapTotalBytes != null)
      '交换空间': s.swapTotalBytes == 0
          ? '未启用'
          : '${formatStatusBytes(s.swapUsedBytes)} / ${formatStatusBytes(s.swapTotalBytes)}',
    if (s.disks.isNotEmpty && s.disks.every((disk) => disk.sizeBytes != null))
      '磁盘容量': formatStatusBytes(
        s.disks.fold<int>(0, (n, d) => n + d.sizeBytes!),
      ),
  };
  if (hardware.isNotEmpty) {
    yield _Section('系统与硬件', child: _Facts(hardware));
  }
}

class _Section extends StatelessWidget {
  _Section(this.title, {required this.child, this.caption, this.onTap})
    : super(key: ValueKey(title));

  final String title;
  final String? caption;
  final Widget child;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
    );
    final heading = Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      runSpacing: 2,
      children: [
        Text(title, style: theme.textTheme.titleMedium),
        if (caption?.isNotEmpty == true)
          Text(caption!, style: theme.textTheme.bodySmall),
      ],
    );
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Material(
        color: theme.colorScheme.surface,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: onTap != null
            ? InkWell(
                key: const ValueKey('server-status-processes'),
                onTap: onTap,
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    spacing: 10,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(child: heading),
                          const SizedBox(width: 8),
                          const Icon(
                            Icons.chevron_right,
                            color: codexMuted,
                            size: 20,
                          ),
                        ],
                      ),
                      child,
                    ],
                  ),
                ),
              )
            : ExpansionTile(
                key: PageStorageKey(title),
                initiallyExpanded: true,
                shape: shape,
                collapsedShape: shape,
                tilePadding: const EdgeInsets.only(left: 15, right: 10),
                iconColor: codexMuted,
                collapsedIconColor: codexMuted,
                childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 15),
                title: heading,
                children: [child],
              ),
      ),
    );
  }
}

class _MountRow extends StatelessWidget {
  const _MountRow(this.fs, this.mount);

  final ServerFileSystem fs;
  final ServerMount? mount;

  @override
  Widget build(BuildContext context) {
    final used = fs.usedBytes;
    final total = fs.totalBytes;
    final percent = total > 0 ? used * 100 / total : null;
    final m = mount;
    return _Usage(
      title: fs.mount,
      percent: percent,
      color: switch (percent ?? 0) {
        >= 88 => codexRed,
        >= 75 => codexAmber,
        _ => codexBlue,
      },
      subtitle: [
        [
          fs.type,
          if (m != null) m.device,
          '${formatStatusBytes(used)} / ${formatStatusBytes(total)}',
        ].join(' · '),
        if (m != null)
          [
            '读 ${formatStatusRate(m.readBytesPerSecond)}',
            '写 ${formatStatusRate(m.writeBytesPerSecond)}',
            if (m.availableBytes != null)
              '可用 ${formatStatusBytes(m.availableBytes)}',
          ].join(' · '),
      ].join('\n'),
    );
  }
}

class _Usage extends StatelessWidget {
  const _Usage({
    required this.title,
    required this.percent,
    this.subtitle,
    this.color = codexAmber,
  });

  final String title;
  final double? percent;
  final String? subtitle;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: codexRaised,
      borderRadius: BorderRadius.circular(11),
    ),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    child: Column(
      spacing: 7,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(title)),
            const SizedBox(width: 6),
            Text(
              _percent(percent),
              style: Theme.of(context).textTheme.labelLarge,
            ),
          ],
        ),
        if (percent != null)
          LinearProgressIndicator(
            value: percent! / 100,
            color: color,
            backgroundColor: codexBorder,
            borderRadius: BorderRadius.circular(4),
          ),
        if (subtitle?.isNotEmpty == true)
          Text(subtitle!, style: Theme.of(context).textTheme.bodySmall),
      ],
    ),
  );
}

class _Grid extends StatelessWidget {
  const _Grid({required this.minWidth, required this.children});

  final double minWidth;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
      final count = ((constraints.maxWidth + 6) / (minWidth * scale + 6))
          .floor()
          .clamp(1, children.length);
      final width = (constraints.maxWidth - 6 * (count - 1)) / count;
      return Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final child in children) SizedBox(width: width, child: child),
        ],
      );
    },
  );
}

class _ProcessTable extends StatelessWidget {
  const _ProcessTable(this.processes);
  final List<ServerProcess> processes;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context).textTheme;
    const headers = ['PID', '进程名', '平均 CPU', '内存'];
    final rows = [
      for (final process in processes.take(5))
        [
          '${process.pid}',
          process.name,
          _percent(process.cpuPercent),
          _percent(process.memoryPercent),
        ],
    ];
    return Table(
      columnWidths: const {1: FlexColumnWidth(1.45)},
      border: const TableBorder(
        horizontalInside: BorderSide(color: codexRaised),
      ),
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      children: [
        for (final row in [headers, ...rows])
          TableRow(
            children: [
              for (var i = 0; i < row.length; i++)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 7),
                  child: _Fit(
                    Text(
                      row[i],
                      style: identical(row, headers)
                          ? theme.bodySmall
                          : theme.bodyMedium,
                    ),
                    alignment: i < 2
                        ? Alignment.centerLeft
                        : Alignment.centerRight,
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge(this.label, {this.color = codexMuted});
  final String label;
  final Color color;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(8),
      color: color.withValues(alpha: .12),
    ),
    child: Text(
      label,
      style: Theme.of(context).textTheme.labelMedium?.copyWith(color: color),
    ),
  );
}

/// Keep the readings in the live list so inspecting a device doesn't
/// interrupt polling or force another full SSH sample.
class _DeviceRow extends StatelessWidget {
  _DeviceRow({required this.id, required this.title, required this.facts})
    : super(key: ValueKey(id));

  final String id;
  final Widget title;
  final Map<String, String> facts;

  @override
  Widget build(BuildContext context) => ListTileTheme(
    horizontalTitleGap: 4,
    child: ExpansionTile(
      key: PageStorageKey(id),
      dense: true,
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.symmetric(vertical: 8),
      iconColor: codexMuted,
      collapsedIconColor: codexMuted,
      title: title,
      children: [_Facts(facts)],
    ),
  );
}

class _Columns extends StatelessWidget {
  const _Columns(
    this.first,
    this.second,
    this.third, {
    this.header = false,
    this.secondary,
    this.highlight = false,
  });

  final String first, second, third;
  final List<String>? secondary;
  final bool header, highlight;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context).textTheme;
    final labels = [first, second, third];
    final primary = header ? theme.bodySmall : theme.labelMedium;
    return Padding(
      padding: EdgeInsets.only(right: header ? 28 : 0),
      child: Row(
        spacing: 4,
        children: [
          for (var i = 0; i < labels.length; i++)
            Expanded(
              flex: i == 2 ? 5 : 6,
              child: Column(
                crossAxisAlignment: i == 0
                    ? CrossAxisAlignment.start
                    : CrossAxisAlignment.end,
                spacing: 3,
                children: [
                  if (i == 0)
                    Text(
                      labels[i],
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: highlight
                          ? primary?.copyWith(color: codexGreen)
                          : primary,
                    )
                  else
                    _Fit(
                      Text(labels[i], style: primary),
                      alignment: Alignment.centerRight,
                    ),
                  if (secondary != null)
                    if (i == 0)
                      Text(
                        secondary![i],
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.bodySmall,
                      )
                    else
                      _Fit(
                        Text(secondary![i], style: theme.bodySmall),
                        alignment: Alignment.centerRight,
                      ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _Facts extends StatelessWidget {
  const _Facts(this.facts);
  final Map<String, String> facts;

  @override
  Widget build(BuildContext context) => SelectionArea(
    child: Column(
      spacing: 10,
      children: [
        for (final item in facts.entries)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 2,
                child: Text(
                  item.key,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 3,
                child: Text(item.value, textAlign: TextAlign.right),
              ),
            ],
          ),
      ],
    ),
  );
}

class _Fit extends StatelessWidget {
  const _Fit(this.child, {this.alignment = Alignment.center});

  final Widget child;
  final Alignment alignment;

  @override
  Widget build(BuildContext context) =>
      FittedBox(fit: BoxFit.scaleDown, alignment: alignment, child: child);
}
