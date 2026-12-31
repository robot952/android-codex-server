import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../domain/server_status.dart';
import 'server_status_charts.dart';
import 'theme.dart';

/// Freeze the preview when opened. Only numeric measurements and the local
/// sample time cross into the share sheet, never arbitrary remote strings.
Future<void> showServerStatusShare(
  BuildContext context,
  List<ServerStatus> history, {
  Future<ShareResult> Function(ShareParams)? share,
}) async {
  if (history.isEmpty) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('暂无可分享的状态数据')));
    return;
  }
  final s = history.last;
  final time = s.sampledAt
      .toLocal()
      .toIso8601String()
      .split('.')
      .first
      .replaceFirst('T', ' ');
  String percent(double? value) =>
      value == null ? '—' : '${value.toStringAsFixed(1)}%';
  final rows = <String, String>{
    'CPU': percent(s.cpuPercent),
    '内存':
        '${formatStatusBytes(s.memoryUsedBytes)} / ${formatStatusBytes(s.memoryTotalBytes)}',
    '磁盘读写':
        '读 ${formatStatusRate(s.diskReadBytesPerSecond)} · 写 ${formatStatusRate(s.diskWriteBytesPerSecond)}',
    '网络速率':
        '↓ ${formatStatusRate(s.downloadBytesPerSecond)} · ↑ ${formatStatusRate(s.uploadBytesPerSecond)}',
    if (s.load1 != null)
      '负载 (1/5/15 分钟)': [
        s.load1,
        s.load5,
        s.load15,
      ].map((v) => v?.toStringAsFixed(2) ?? '—').join(' / '),
    if (s.uptime case final up?)
      '运行时间': '${up.inDays} 天 ${up.inHours % 24} 时 ${up.inMinutes % 60} 分',
  };
  await showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _ShareSheet(time, rows, share ?? SharePlus.instance.share),
  );
}

class _ShareSheet extends StatefulWidget {
  const _ShareSheet(this.time, this.rows, this.share);
  final String time;
  final Map<String, String> rows;
  final Future<ShareResult> Function(ShareParams) share;

  @override
  State<_ShareSheet> createState() => _ShareSheetState();
}

class _ShareSheetState extends State<_ShareSheet> {
  final _poster = GlobalKey();
  bool _busy = false;
  String? _notice;

  Future<void> _export({required bool image}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    String? notice;
    try {
      if (image) {
        final boundary =
            _poster.currentContext!.findRenderObject() as RenderRepaintBoundary;
        final snapshot = await boundary.toImage(
          pixelRatio: math.min(3.0, 1080 / boundary.size.width),
        );
        late final ByteData? bytes;
        try {
          bytes = await snapshot.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          snapshot.dispose();
        }
        if (!mounted || ModalRoute.isCurrentOf(context) != true) return;
        if (bytes == null) throw StateError('未生成图片');
        await widget.share(
          ShareParams(
            subject: '服务器状态',
            files: [
              XFile.fromData(
                Uint8List.sublistView(bytes),
                mimeType: 'image/png',
              ),
            ],
            fileNameOverrides: const ['server-status.png'],
          ),
        );
      } else {
        final text = [
          '服务器状态 · ${widget.time}',
          for (final item in widget.rows.entries) '${item.key}  ${item.value}',
        ].join('\n');
        await Clipboard.setData(ClipboardData(text: text));
        notice = '已复制状态文本';
      }
    } catch (_) {
      notice = image ? '分享图片失败，请重试' : '复制失败，请重试';
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _notice = notice;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          spacing: 12,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            RepaintBoundary(
              key: _poster,
              child: Container(
                padding: const EdgeInsets.all(18),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      Color(0xff213a3c),
                      Color(0xff20262e),
                      Color(0xff202127),
                    ],
                  ),
                ),
                child: Column(
                  spacing: 12,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.insights, color: codexGreen),
                        const SizedBox(width: 8),
                        Expanded(child: Text('服务器状态', style: text.titleLarge)),
                      ],
                    ),
                    Text(widget.time, style: text.bodySmall),
                    const Divider(height: 1),
                    for (final item in widget.rows.entries)
                      Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 12,
                        runSpacing: 4,
                        children: [
                          Text(item.key, style: text.bodySmall),
                          Text(item.value, style: text.labelLarge),
                        ],
                      ),
                  ],
                ),
              ),
            ),
            Text('仅分享上方内容，已隐藏主机名、地址和进程信息。', style: text.bodySmall),
            if (_notice != null) Text(_notice!, textAlign: TextAlign.center),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: _busy ? null : () => _export(image: false),
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  label: const Text('复制文本'),
                ),
                FilledButton.icon(
                  onPressed: _busy ? null : () => _export(image: true),
                  icon: const Icon(Icons.share_rounded, size: 18),
                  label: const Text('分享图片'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
