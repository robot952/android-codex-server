import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../domain/server_status.dart';

String formatStatusBytes(num? bytes) {
  if (bytes == null || bytes < 0 || !bytes.isFinite) return '—';
  const units = ['B', 'KB', 'MB', 'GB', 'TB', 'PB'];
  var amount = bytes.toDouble();
  var unit = 0;
  while (amount >= 1024 && unit < units.length - 1) {
    amount /= 1024;
    unit++;
  }
  final digits = unit == 0 || amount >= 100 ? 0 : 1;
  return '${amount.toStringAsFixed(digits)} ${units[unit]}';
}

String formatStatusRate(num? bytesPerSecond) {
  final size = formatStatusBytes(bytesPerSecond);
  return size == '—' ? size : '$size/s';
}

enum _Metric {
  cpu('CPU', 'CPU 使用率', Icons.memory, 0xff76b2ff, 0xff405bcc),
  memory('内存', '内存使用率', Icons.view_week_outlined, 0xff63d3a3, 0xff147c55),
  disk('磁盘读写', '磁盘总读写速度', Icons.storage, 0xffffb667, 0xffae5318),
  network('网络速率', '网络总速率', Icons.swap_vert, 0xffc09bff, 0xff8145ba);

  const _Metric(this.name, this.title, this.icon, this.dark, this.light);
  final String name, title;
  final IconData icon;
  final int dark, light;

  Color color(BuildContext context) =>
      Color(Theme.of(context).brightness == Brightness.dark ? dark : light);

  static double? _sum(int? a, int? b) =>
      a == null || b == null ? null : (a + b).toDouble();

  double? value(ServerStatus s) => switch (this) {
    cpu => s.cpuPercent,
    memory => s.memoryPercent,
    disk => _sum(s.diskReadBytesPerSecond, s.diskWriteBytesPerSecond),
    network => _sum(s.downloadBytesPerSecond, s.uploadBytesPerSecond),
  };

  String format(double? value) {
    if (value == null) return '—';
    return switch (this) {
      cpu || memory => '${value.toStringAsFixed(1)}%',
      disk || network => formatStatusRate(value),
    };
  }

  String detail(ServerStatus s) => switch (this) {
    cpu => [
      if (s.cores.isNotEmpty) '${s.cores.length} 线程',
      '负载 ${s.load1?.toStringAsFixed(2) ?? '—'}',
    ].join(' · '),
    memory =>
      '${formatStatusBytes(s.memoryUsedBytes)} / ${formatStatusBytes(s.memoryTotalBytes)}',
    disk =>
      '读 ${formatStatusRate(s.diskReadBytesPerSecond)} · 写 ${formatStatusRate(s.diskWriteBytesPerSecond)}',
    network =>
      '↓ ${formatStatusRate(s.downloadBytesPerSecond)} · ↑ ${formatStatusRate(s.uploadBytesPerSecond)}',
  };
}

typedef _Sample = ({double age, double? value});

/// Read-only view of the current page's snapshots, oldest first.
class ServerStatusCharts extends StatefulWidget {
  const ServerStatusCharts({super.key, required this.history});

  final List<ServerStatus> history;

  @override
  State<ServerStatusCharts> createState() => _ServerStatusChartsState();
}

class _ServerStatusChartsState extends State<ServerStatusCharts>
    with AutomaticKeepAliveClientMixin {
  _Metric _metric = _Metric.cpu;
  int _minutes = 5;

  // Preserve the selected chart while the user scrolls down to the hardware cards.
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final latest = widget.history.lastOrNull;
    final series = {for (final m in _Metric.values) m: <_Sample>[]};
    for (final s in widget.history) {
      final age =
          latest!.sampledAt.difference(s.sampledAt).inMilliseconds / 1000;
      if (age < 0 || age > _minutes * 60) continue;
      for (final metric in _Metric.values) {
        series[metric]!.add((age: age, value: metric.value(s)));
      }
    }
    final samples = series[_metric]!;
    // Fit a short session to the plot without inventing a full window of readings.
    final seconds = math.max(15, samples.firstOrNull?.age.ceil() ?? 0);
    final text = Theme.of(context).textTheme;
    final color = _metric.color(context);
    final scheme = Theme.of(context).colorScheme;
    final scale = MediaQuery.textScalerOf(context);
    final values = samples.map((p) => p.value).nonNulls;
    final peak = values.isEmpty ? null : values.reduce(math.max);
    final mean = values.isEmpty
        ? null
        : values.reduce((a, b) => a + b) / values.length;

    // Keep both cards aligned when a long number or unit has to scale down.
    Widget line(String value, TextStyle? style) {
      final size = style?.fontSize ?? 12;
      return SizedBox(
        height: math.min(scale.scale(size), size * 1.6) * 1.35,
        child: _FitText(value, style),
      );
    }

    Widget tile(_Metric m) {
      final accent = m.color(context);
      final selected = m == _metric;
      final points = series[m]!;
      final surface = scheme.surface;
      return Expanded(
        child: Semantics(
          selected: selected,
          button: true,
          child: Material(
            color: selected
                ? Color.alphaBlend(accent.withValues(alpha: .08), surface)
                : surface,
            shape: RoundedRectangleBorder(
              side: BorderSide(color: selected ? accent : Colors.transparent),
              borderRadius: BorderRadius.circular(16),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => setState(() => _metric = m),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 11, 12, 7),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(m.icon, size: 17, color: accent),
                        const SizedBox(width: 6),
                        Expanded(child: line(m.name, text.labelLarge)),
                        if (selected)
                          Icon(Icons.circle, size: 6, color: accent),
                      ],
                    ),
                    const SizedBox(height: 4),
                    line(
                      m.format(points.lastOrNull?.value),
                      text.headlineSmall,
                    ),
                    line(
                      latest == null ? '—' : m.detail(latest),
                      text.bodySmall,
                    ),
                    const SizedBox(height: 7),
                    SizedBox(
                      width: double.infinity,
                      height: 30,
                      child: CustomPaint(
                        painter: _Line(points, seconds, accent),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        Row(spacing: 10, children: [tile(_Metric.cpu), tile(_Metric.memory)]),
        Row(spacing: 10, children: [tile(_Metric.disk), tile(_Metric.network)]),
        Material(
          color: scheme.surface,
          borderRadius: BorderRadius.circular(16),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10,
              children: [
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  children: [
                    Text(_metric.title, style: text.titleMedium),
                    Wrap(
                      children: [
                        for (final n in [1, 5])
                          Semantics(
                            selected: n == _minutes,
                            child: TextButton(
                              onPressed: () => setState(() => _minutes = n),
                              style: TextButton.styleFrom(
                                foregroundColor: n == _minutes
                                    ? color
                                    : scheme.onSurfaceVariant,
                                backgroundColor: n == _minutes
                                    ? color.withValues(alpha: .13)
                                    : null,
                                textStyle: text.labelMedium,
                              ),
                              child: Text('$n 分钟'),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
                Wrap(
                  spacing: 16,
                  children: [
                    Text('平均 ${_metric.format(mean)}', style: text.bodySmall),
                    Text('峰值 ${_metric.format(peak)}', style: text.bodySmall),
                  ],
                ),
                if (peak == null)
                  SizedBox(
                    height: 132,
                    child: Center(
                      child: Text(
                        samples.length <= 1 ? '等待采样' : '暂无数据',
                        style: text.bodySmall,
                      ),
                    ),
                  )
                else
                  _Plot(
                    key: ValueKey((_metric, _minutes)),
                    metric: _metric,
                    samples: samples,
                    seconds: seconds,
                    peak: peak,
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _FitText extends StatelessWidget {
  const _FitText(this.label, this.style);
  final String label;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => FittedBox(
    fit: BoxFit.scaleDown,
    alignment: Alignment.centerLeft,
    child: Text(label, maxLines: 1, style: style),
  );
}

String _ageLabel(int seconds) {
  if (seconds == 0) return '当前';
  if (seconds < 60) return '$seconds 秒前';
  if (seconds % 60 == 0) return '${seconds ~/ 60} 分钟前';
  return '${seconds ~/ 60} 分 ${seconds % 60} 秒前';
}

class _Plot extends StatefulWidget {
  const _Plot({
    super.key,
    required this.metric,
    required this.samples,
    required this.seconds,
    required this.peak,
  });

  final _Metric metric;
  final List<_Sample> samples;
  final int seconds;
  final double peak;

  @override
  State<_Plot> createState() => _PlotState();
}

class _PlotState extends State<_Plot> {
  double? _fraction;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodySmall;
    final seconds = widget.seconds;
    return Column(
      children: [
        SizedBox(
          height: 128,
          child: Row(
            spacing: 6,
            children: [
              SizedBox(
                width: 56,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (widget.peak > 0) ...[
                      _FitText(widget.metric.format(widget.peak), style),
                      _FitText(widget.metric.format(widget.peak / 2), style),
                    ] else
                      const Spacer(),
                    _FitText('0', style),
                  ],
                ),
              ),
              Expanded(child: LayoutBuilder(builder: _interactivePlot)),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 5, left: 62),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(child: _FitText(_ageLabel(seconds), style)),
              Flexible(child: _FitText('当前', style)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _interactivePlot(BuildContext context, BoxConstraints constraints) {
    final scheme = Theme.of(context).colorScheme;
    final color = widget.metric.color(context);
    final style = Theme.of(context).textTheme.bodySmall;
    final seconds = widget.seconds;
    _Sample closest(double fraction) {
      final target = (1 - fraction) * seconds;
      return widget.samples.reduce(
        (a, b) => (a.age - target).abs() < (b.age - target).abs() ? a : b,
      );
    }

    final chosen = _fraction == null ? null : closest(_fraction!);
    final width = constraints.maxWidth;
    void select(Offset position, {bool toggle = false}) {
      final fraction = (position.dx / width).clamp(0.0, 1.0);
      final next = closest(fraction);
      if (next == chosen && !toggle) return;
      setState(() => _fraction = next == chosen ? null : fraction);
    }

    return GestureDetector(
      key: const ValueKey('server-status-plot'),
      behavior: HitTestBehavior.opaque,
      onTapUp: (e) => select(e.localPosition, toggle: true),
      onHorizontalDragStart: (e) => select(e.localPosition),
      onHorizontalDragUpdate: (e) => select(e.localPosition),
      onHorizontalDragEnd: (_) => setState(() => _fraction = null),
      child: Stack(
        fit: StackFit.expand,
        children: [
          RepaintBoundary(
            child: CustomPaint(
              painter: _Line(
                widget.samples,
                seconds,
                color,
                grid: Theme.of(context).dividerColor,
              ),
            ),
          ),
          if (chosen != null) ...[
            Positioned(
              left: (1 - chosen.age / seconds) * (width - 1),
              top: 0,
              bottom: 0,
              child: ColoredBox(color: color, child: const SizedBox(width: 1)),
            ),
            Align(
              alignment: Alignment.topCenter,
              child: Material(
                color: scheme.inverseSurface,
                borderRadius: BorderRadius.circular(8),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  child: _FitText(
                    '${_ageLabel(chosen.age.round())} · ${widget.metric.format(chosen.value)}',
                    style?.copyWith(color: scheme.onInverseSurface),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _Line extends CustomPainter {
  _Line(this.points, this.seconds, this.color, {this.grid});
  final List<_Sample> points;
  final int seconds;
  final Color color;
  final Color? grid;

  @override
  void paint(Canvas canvas, Size size) {
    final pad = grid == null ? 3.0 : 8.0;
    final bottom = size.height - pad;
    if (grid != null) {
      final guide = Paint()..color = grid!;
      for (final y in [pad, size.height / 2, bottom]) {
        canvas.drawLine(Offset(0, y), Offset(size.width, y), guide);
      }
    }
    final values = points.map((p) => p.value).nonNulls;
    if (values.isEmpty) return;
    final peak = values.reduce(math.max);
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = grid == null ? 1.5 : 2;
    final fill = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [color.withValues(alpha: .30), color.withValues(alpha: 0)],
      ).createShader(Offset.zero & size);
    final path = Path();
    double? lastAge;
    var firstX = 0.0;
    var last = Offset.zero;

    void finish() {
      if (lastAge == null) return;
      canvas.drawPath(path, stroke);
      path
        ..lineTo(last.dx, bottom)
        ..lineTo(firstX, bottom)
        ..close();
      canvas.drawPath(path, fill);
      canvas.drawCircle(last, grid == null ? 1.5 : 3, Paint()..color = color);
      path.reset();
      lastAge = null;
    }

    for (final p in points) {
      final value = p.value;
      // Do not draw a line across unavailable metrics or a suspended connection.
      if (value == null || (lastAge != null && lastAge! - p.age > 15)) finish();
      if (value == null) continue;
      final x = (1 - p.age / seconds) * size.width;
      final y = peak == 0 ? bottom : bottom - value / peak * (bottom - pad);
      if (lastAge == null) {
        firstX = x;
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
      last = Offset(x, y);
      lastAge = p.age;
    }
    finish();
  }

  @override
  bool shouldRepaint(_Line oldDelegate) =>
      points != oldDelegate.points ||
      seconds != oldDelegate.seconds ||
      color != oldDelegate.color ||
      grid != oldDelegate.grid;
}
