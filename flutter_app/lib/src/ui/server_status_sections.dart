import 'package:flutter/material.dart';

import '../domain/server_status.dart';
import 'server_status_charts.dart';
import 'theme.dart';

String _percent(double? value) =>
    value == null ? '—' : '${value.toStringAsFixed(1)}%';

Iterable<Widget> serverStatusSections(
  BuildContext context,
  ServerStatus s,
) sync* {
  if (s.cores.isNotEmpty) {
    yield _Section(
      'CPU 核心',
      caption: '${s.cores.length} 个逻辑核心',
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

  if (s.processes.isNotEmpty) {
    yield _Section(
      '进程',
      caption: '平均 CPU 占用前 ${s.processes.length} 名',
      child: _Table(
        headers: const ['PID', '进程名', 'CPU', '内存'],
        rows: [
          for (final p in s.processes)
            [
              '${p.pid}',
              p.name,
              _percent(p.cpuPercent),
              _percent(p.memoryPercent),
            ],
        ],
      ),
    );
  }

  if (s.fileSystems.isNotEmpty) {
    yield _Section(
      '文件系统',
      caption: '${s.fileSystems.length} 个挂载点',
      child: Column(
        spacing: 8,
        children: [
          for (final fs in s.fileSystems)
            _Usage(
              title: fs.mount,
              percent: 100 * fs.usedBytes / fs.totalBytes,
              subtitle:
                  '${fs.type}  ·  ${formatStatusBytes(fs.usedBytes)} / ${formatStatusBytes(fs.totalBytes)}',
            ),
        ],
      ),
    );
  }

  if (s.interfaces.isNotEmpty || s.tcpEstablished != null) {
    yield _Section(
      '网络接口与 TCP',
      caption: '${s.interfaces.length} 个接口',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12,
        children: [
          if (s.interfaces.isNotEmpty)
            _Table(
              headers: const ['网卡', '↓ 下载', '↑ 上传'],
              rows: [
                for (final nic in s.interfaces)
                  [
                    nic.name,
                    formatStatusRate(nic.downloadBytesPerSecond),
                    formatStatusRate(nic.uploadBytesPerSecond),
                  ],
              ],
            ),
          if (s.tcpEstablished != null)
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final label in [
                  '已建立 ${s.tcpEstablished}',
                  if (s.tcpListening != null) '监听 ${s.tcpListening}',
                  if (s.tcpTimeWait != null) 'TIME_WAIT ${s.tcpTimeWait}',
                ])
                  Container(
                    padding: const EdgeInsets.symmetric(
                      vertical: 5,
                      horizontal: 10,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(22),
                      color: codexRaised,
                    ),
                    child: Text(
                      label,
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  if (s.temperatures.isNotEmpty) {
    yield _Section(
      '温度传感器',
      caption: '${s.temperatures.length} 个读数',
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
                  Text(
                    t.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 3),
                  _Fit(
                    Text(
                      '${t.celsius.toStringAsFixed(1)} °C',
                      style: Theme.of(context).textTheme.titleLarge,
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
      child: Column(
        spacing: 8,
        children: [
          for (final gpu in s.gpus)
            _Usage(
              title: '${gpu.name} · 使用率',
              percent: gpu.busyPercent,
              subtitle: gpu.memoryPercent == null
                  ? null
                  : '显存 ${_percent(gpu.memoryPercent)}',
              color: codexGreen,
            ),
        ],
      ),
    );
  }

  final hardware = <String, String?>{
    '主机名': s.hostname,
    '系统': s.os,
    '内核': s.kernel,
    '架构': s.architecture,
    '处理器': s.cpuModel,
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
  }..removeWhere((_, value) => value == null);
  if (hardware.isNotEmpty) {
    yield _Section(
      '系统与硬件',
      child: Column(
        spacing: 10,
        children: [
          for (final item in hardware.entries)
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
                  child: Text(item.value!, textAlign: TextAlign.right),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  _Section(this.title, {required this.child, this.caption})
    : super(key: ValueKey(title));

  final String title;
  final String? caption;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(16),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Material(
        color: theme.colorScheme.surface,
        shape: shape,
        clipBehavior: Clip.antiAlias,
        child: ExpansionTile(
          key: PageStorageKey(title),
          initiallyExpanded: true,
          shape: shape,
          collapsedShape: shape,
          tilePadding: const EdgeInsets.only(left: 15, right: 10),
          iconColor: codexMuted,
          collapsedIconColor: codexMuted,
          childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 15),
          title: Row(
            children: [
              Expanded(child: Text(title, style: theme.textTheme.titleMedium)),
              if (caption != null)
                Flexible(
                  child: Text(
                    caption!,
                    textAlign: TextAlign.right,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
            ],
          ),
          children: [child],
        ),
      ),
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
            Expanded(
              child: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
            ),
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
        if (subtitle != null)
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

class _Table extends StatelessWidget {
  const _Table({required this.headers, required this.rows});

  final List<String> headers;
  final List<List<String>> rows;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context).textTheme;
    final process = headers.length == 4;
    return Table(
      columnWidths: process ? const {1: FlexColumnWidth(1.45)} : null,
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
                    alignment: i < (process ? 2 : 1)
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

class _Fit extends StatelessWidget {
  const _Fit(this.child, {this.alignment = Alignment.center});

  final Widget child;
  final Alignment alignment;

  @override
  Widget build(BuildContext context) =>
      FittedBox(fit: BoxFit.scaleDown, alignment: alignment, child: child);
}
