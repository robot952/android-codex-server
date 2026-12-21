part of 'work_screen.dart';

typedef _SaveMcpImage = Future<void> Function(BuildContext, Uint8List, String);

class _McpIntegrationMark extends StatelessWidget {
  const _McpIntegrationMark({this.size = 18});

  final double size;

  @override
  Widget build(BuildContext context) => CustomPaint(
    key: const ValueKey('mcp-integration-mark'),
    size: Size.square(size),
    painter: _McpIntegrationMarkPainter(
      IconTheme.of(context).color ?? codexMuted,
    ),
  );
}

class _McpIntegrationMarkPainter extends CustomPainter {
  const _McpIntegrationMarkPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 20;
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8 * scale;
    final nodes = <Offset>[
      Offset(5.5 * scale, 5.5 * scale),
      Offset(14.5 * scale, 5.5 * scale),
      Offset(5.5 * scale, 14.5 * scale),
      Offset(14.5 * scale, 14.5 * scale),
    ];
    for (final node in nodes) {
      canvas.drawCircle(node, 3.1 * scale, stroke);
    }
    final links = Paint()
      ..color = color.withValues(alpha: 0.78)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.45 * scale
      ..strokeCap = StrokeCap.round;
    canvas
      ..drawLine(
        Offset(8.8 * scale, 5.5 * scale),
        Offset(11.2 * scale, 5.5 * scale),
        links,
      )
      ..drawLine(
        Offset(8.8 * scale, 14.5 * scale),
        Offset(11.2 * scale, 14.5 * scale),
        links,
      )
      ..drawLine(
        Offset(5.5 * scale, 8.8 * scale),
        Offset(5.5 * scale, 11.2 * scale),
        links,
      )
      ..drawLine(
        Offset(14.5 * scale, 8.8 * scale),
        Offset(14.5 * scale, 11.2 * scale),
        links,
      );
  }

  @override
  bool shouldRepaint(_McpIntegrationMarkPainter oldDelegate) =>
      oldDelegate.color != color;
}

String _integrationLabel(String server) {
  final name = server.trim().replaceFirst(
    RegExp(r'[ _-]+mcp$', caseSensitive: false),
    '',
  );
  if (name.toLowerCase() == 'mcp') return 'MCP';
  return '${name.toLowerCase() == "windows" ? "Windows" : name} MCP';
}

class _McpTimelineGroup extends StatefulWidget {
  const _McpTimelineGroup({
    required this.entries,
    required this.onSaveImage,
    required this.onTextSelectionChanged,
  });

  final List<TimelineEntry> entries;
  final _SaveMcpImage onSaveImage;
  final VoidCallback onTextSelectionChanged;

  @override
  State<_McpTimelineGroup> createState() => _McpTimelineGroupState();
}

class _McpTimelineGroupState extends State<_McpTimelineGroup> {
  bool _open = false;
  final _expanded = <String>{};

  @override
  Widget build(BuildContext context) {
    final calls = widget.entries;
    final first = calls.first;
    final single = calls.length == 1;
    final running = calls.any(_commandIsRunning);
    final failure = calls
        .map((e) => _terminalCommandStatus(e.status))
        .whereType<_CommandStatus>()
        .where((s) => s.color == codexRed)
        .firstOrNull;
    final name = _integrationLabel(first.toolServer);
    final label = single
        ? '$name · ${first.title}'
        : '${running ? "正在使用" : "已使用"} $name 集成';
    return Column(
      key: ValueKey('mcp-group-${first.id}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _CommandDisclosureRow(
          label: label,
          icon: const _McpIntegrationMark(size: 16),
          status:
              failure ??
              (single && !running
                  ? _terminalCommandStatus(first.status)
                  : null),
          running: running,
          expanded: _open,
          onTap: () => setState(() {
            _open = !_open;
            if (single) _toggle(first.id);
          }),
        ),
        if (_open)
          Container(
            margin: const EdgeInsets.only(left: 11),
            padding: const EdgeInsets.only(left: 9),
            decoration: const BoxDecoration(
              border: Border(left: BorderSide(color: _workBorder)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final entry in calls)
                  Column(
                    key: ValueKey('mcp-call-${entry.id}'),
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (!single)
                        _CommandDisclosureRow(
                          label: entry.title,
                          icon: const _McpIntegrationMark(size: 14),
                          running: _commandIsRunning(entry),
                          status: _terminalCommandStatus(entry.status),
                          expanded: _expanded.contains(entry.id),
                          onTap: () => setState(() => _toggle(entry.id)),
                        ),
                      if (single || _expanded.contains(entry.id))
                        if (entry.detailsItemId.isNotEmpty)
                          _HistoryDetailsLoader(entry: entry)
                        else
                          _McpDetails(
                            entry: entry,
                            onTextSelectionChanged:
                                widget.onTextSelectionChanged,
                            onSaveImage: widget.onSaveImage,
                          ),
                    ],
                  ),
              ],
            ),
          ),
      ],
    );
  }

  void _toggle(String id) {
    if (!_expanded.remove(id)) _expanded.add(id);
  }
}

class _McpDetails extends StatelessWidget {
  const _McpDetails({
    required this.entry,
    required this.onTextSelectionChanged,
    required this.onSaveImage,
  });

  final TimelineEntry entry;
  final VoidCallback onTextSelectionChanged;
  final _SaveMcpImage onSaveImage;

  @override
  Widget build(BuildContext context) {
    final images = entry.toolImageDataUris;
    final running = _commandIsRunning(entry);
    final response = running && entry.output.isNotEmpty
        ? entry.output
        : entry.text;
    Widget block(String label, String text) => Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: _workRaised,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: _workBorder),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: Theme.of(
              context,
            ).textTheme.labelSmall?.copyWith(color: codexMuted),
          ),
          const SizedBox(height: 5),
          _BoundedSelectableText(
            text,
            onSelectionChanged: onTextSelectionChanged,
          ),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (entry.toolArguments.isNotEmpty) block('参数', entry.toolArguments),
        if (response.trim().isNotEmpty)
          block(
            running
                ? '进度'
                : entry.status == 'failed'
                ? '错误'
                : '纯文本',
            response,
          )
        else if (images.isEmpty)
          Text(
            running ? '正在等待工具返回…' : '暂无工具详情',
            style: const TextStyle(color: codexMuted),
          ),
        for (final uri in images) _McpImage(uri: uri, onSaveImage: onSaveImage),
      ],
    );
  }
}

/// Decode only expanded calls. Reuse the same bytes across progress updates.
class _McpImage extends StatefulWidget {
  const _McpImage({required this.uri, required this.onSaveImage});
  final String uri;
  final _SaveMcpImage onSaveImage;

  @override
  State<_McpImage> createState() => _McpImageState();
}

class _McpImageState extends State<_McpImage> {
  late Uint8List? _bytes = _decode();

  @override
  void didUpdateWidget(_McpImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.uri != oldWidget.uri) _bytes = _decode();
  }

  Uint8List? _decode() {
    final uri = widget.uri;
    if (uri.length > (codexMaxMcpToolImageBytes + 2) ~/ 3 * 4 + 64) return null;
    try {
      final data = UriData.parse(uri);
      if (!data.isBase64 || !data.mimeType.startsWith('image/')) return null;
      final bytes = data.contentAsBytes();
      return bytes.isEmpty || bytes.length > codexMaxMcpToolImageBytes
          ? null
          : bytes;
    } on FormatException {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    const error = Text('图片无法显示', style: TextStyle(color: codexMuted));
    final bytes = _bytes;
    if (bytes == null) return error;
    final fileName =
        'MCP-${widget.uri.startsWith("data:image/jpeg")
            ? "截图.jpg"
            : widget.uri.startsWith("data:image/webp")
            ? "截图.webp"
            : widget.uri.startsWith("data:image/gif")
            ? "截图.gif"
            : "截图.png"}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Semantics(
        button: true,
        label: '查看 MCP 图片',
        child: GestureDetector(
          onTap: () => showDialog<bool>(
            context: context,
            builder: (dialogContext) => _RemoteImageDialog(
              bytes: bytes,
              path: fileName,
              fileName: fileName,
              canReload: false,
              onSave: () => widget.onSaveImage(dialogContext, bytes, fileName),
            ),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 260),
              child: Image(
                key: const Key('mcp-image'),
                image: ResizeImage(
                  MemoryImage(bytes),
                  width: 960,
                  height: 960,
                  policy: ResizeImagePolicy.fit,
                ),
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) => error,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
