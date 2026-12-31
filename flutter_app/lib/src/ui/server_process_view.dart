import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../domain/server_process.dart';
import 'server_status_charts.dart';
import 'theme.dart';

/// The process list only filters the last SSH snapshot. Typing, sorting and
/// switching between user and kernel processes never fetch another snapshot.
class ServerProcessView extends StatefulWidget {
  const ServerProcessView({
    super.key,
    required this.hostName,
    required this.snapshot,
    required this.error,
    required this.loading,
    required this.intervalSeconds,
    required this.onIntervalChanged,
    required this.onRefresh,
    required this.onSignal,
    required this.onBack,
  });

  final String hostName;
  final ServerProcessSnapshot? snapshot;
  final String? error;
  final bool loading;
  final int intervalSeconds;
  final ValueChanged<int> onIntervalChanged;
  final Future<void> Function() onRefresh;
  final Future<void> Function(ServerProcessInfo, ProcessSignal) onSignal;
  final VoidCallback onBack;

  @override
  State<ServerProcessView> createState() => _ServerProcessViewState();
}

enum _Sort {
  cpu('CPU'),
  memory('内存'),
  rss('RSS'),
  read('读取'),
  write('写入'),
  pid('PID', descending: false),
  user('用户', descending: false),
  name('名称', descending: false);

  const _Sort(this.label, {this.descending = true});
  final String label;
  final bool descending;

  num? _number(ServerProcessInfo p) => switch (this) {
    cpu => p.cpuPercent,
    memory => p.memoryPercent,
    rss => p.rssBytes,
    read => p.readBytesPerSecond,
    write => p.writeBytesPerSecond,
    pid => p.pid,
    user || name => null,
  };

  int compare(ServerProcessInfo a, ServerProcessInfo b, bool desc) {
    int result;
    if (this == user || this == name) {
      result = this == user
          ? a.user.compareTo(b.user)
          : a.name.compareTo(b.name);
    } else {
      final x = _number(a), y = _number(b);
      // An unreadable counter is not a zero and belongs at the end either way.
      if (x == null && y != null) return 1;
      if (y == null && x != null) return -1;
      result = x == null || y == null ? 0 : x.compareTo(y);
    }
    if (result == 0) return a.pid.compareTo(b.pid);
    return desc ? -result : result;
  }
}

class _ServerProcessViewState extends State<ServerProcessView> {
  final _search = TextEditingController();
  _Sort _sort = _Sort.cpu;
  bool _descending = true;
  bool _includeKernel = false;
  late List<ServerProcessInfo> _rows;
  bool get _canAct => !widget.loading && widget.error == null;

  @override
  void initState() {
    super.initState();
    _filter();
  }

  @override
  void didUpdateWidget(ServerProcessView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.snapshot != oldWidget.snapshot) _filter();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _filter() {
    final query = _search.text.trim().toLowerCase();
    final processes = widget.snapshot?.processes ?? const <ServerProcessInfo>[];
    _rows = processes.where((p) {
      if (!_includeKernel && p.kernel) return false;
      return query.isEmpty ||
          p.name.toLowerCase().contains(query) ||
          p.command.toLowerCase().contains(query) ||
          p.user.toLowerCase().contains(query) ||
          p.pid.toString().contains(query);
    }).toList()..sort((a, b) => _sort.compare(a, b, _descending));
  }

  Future<void> _details(ServerProcessInfo p) async {
    final signal = await showModalBottomSheet<ProcessSignal>(
      context: context,
      showDragHandle: true,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (context) =>
          _ProcessDetails(process: p, canAct: _canAct && p.canSignal),
    );
    if (mounted && signal != null) await _confirm(p, signal);
  }

  Future<void> _confirm(ServerProcessInfo p, ProcessSignal signal) async {
    if (!_canAct || !p.canSignal) return;
    final host = widget.hostName;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text('${signal.action}进程？'),
        content: Text(
          '服务器　$host\n进程　${p.name} (PID ${p.pid})\n用户　${p.user}\n\n${signal.warning}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('process-confirm-signal'),
            style: FilledButton.styleFrom(
              backgroundColor: signal.color,
              foregroundColor: codexBackground,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(signal.action),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    // Never let a refresh or a recycled list row retarget a confirmation.
    if (!_canAct ||
        host != widget.hostName ||
        !(widget.snapshot?.processes.contains(p) ?? false)) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('进程状态已变化，请刷新后重新选择。')));
      return;
    }
    await widget.onSignal(p, signal);
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = widget.snapshot;
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: AppBar(
        leading: BackButton(onPressed: widget.onBack),
        titleSpacing: 0,
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: codexBlue.withValues(alpha: .14),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(
                Icons.format_list_bulleted_rounded,
                size: 18,
                color: codexBlue,
              ),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: MediaQuery.withClampedTextScaling(
                maxScaleFactor: 1.25,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('进程', style: text.titleMedium),
                    Text(
                      widget.hostName,
                      style: text.bodySmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '刷新进程',
            onPressed: widget.loading ? null : widget.onRefresh,
            icon: widget.loading
                ? const SizedBox.square(
                    dimension: 19,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
          ),
          PopupMenuButton<int>(
            tooltip: '自动刷新',
            icon: Icon(
              Icons.more_vert,
              color: widget.intervalSeconds > 0 ? codexGreen : null,
            ),
            onSelected: widget.onIntervalChanged,
            itemBuilder: (_) => [
              for (final seconds in [0, 3, 5, 10, 30])
                CheckedPopupMenuItem(
                  value: seconds,
                  checked: widget.intervalSeconds == seconds,
                  child: Text(seconds == 0 ? '手动刷新' : '每 $seconds 秒刷新'),
                ),
            ],
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: RefreshIndicator(
          onRefresh: widget.onRefresh,
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 14,
                    children: [
                      if (widget.error case final error?)
                        Text(error, style: const TextStyle(color: codexAmber)),
                      if (snapshot == null && widget.loading)
                        Center(child: Text('正在读取进程…', style: text.bodySmall)),
                      if (snapshot != null) ...[
                        _Overview(snapshot),
                        if (snapshot.truncated)
                          const Text(
                            '进程列表过长，仅显示部分进程。',
                            style: TextStyle(color: codexAmber),
                          ),
                        _filters(context),
                        Row(
                          children: [
                            Expanded(child: Text('进程', style: text.titleSmall)),
                            Text('${_rows.length}', style: text.bodySmall),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              if (snapshot != null && _rows.isEmpty)
                SliverToBoxAdapter(
                  child: Center(
                    child: Text(
                      _search.text.trim().isNotEmpty ? '没有匹配的进程' : '暂无进程',
                      style: text.bodyMedium,
                    ),
                  ),
                ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 24),
                sliver: SliverList.builder(
                  itemCount: _rows.length,
                  itemBuilder: (context, i) {
                    final p = _rows[i];
                    return _ProcessRow(
                      key: ValueKey((p.pid, p.startTicks)),
                      process: p,
                      first: i == 0,
                      last: i == _rows.length - 1,
                      onDetails: () => _details(p),
                      onSignal: _canAct && p.canSignal
                          ? (signal) => _confirm(p, signal)
                          : null,
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _filters(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [
        Row(
          spacing: 8,
          children: [
            Expanded(
              child: TextField(
                controller: _search,
                onChanged: (_) => setState(_filter),
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.search,
                style: Theme.of(context).textTheme.bodyMedium,
                decoration: InputDecoration(
                  hintText: '名称、命令、用户或 PID',
                  hintMaxLines: 1,
                  prefixIcon: const Icon(Icons.search, size: 19),
                  suffixIcon: _search.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清除筛选',
                          onPressed: () {
                            _search.clear();
                            setState(_filter);
                          },
                          icon: const Icon(Icons.close, size: 18),
                        ),
                  border: const OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(28)),
                  ),
                  enabledBorder: const OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(28)),
                    borderSide: BorderSide.none,
                  ),
                  focusedBorder: const OutlineInputBorder(
                    borderRadius: BorderRadius.all(Radius.circular(28)),
                    borderSide: BorderSide(color: codexAmber),
                  ),
                ),
              ),
            ),
            Material(
              color: codexRaised,
              shape: const StadiumBorder(),
              clipBehavior: Clip.antiAlias,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  PopupMenuButton<_Sort>(
                    tooltip: '排序字段',
                    onSelected: (sort) => setState(() {
                      _descending = sort == _sort
                          ? !_descending
                          : sort.descending;
                      _sort = sort;
                      _filter();
                    }),
                    itemBuilder: (_) => [
                      for (final sort in _Sort.values)
                        CheckedPopupMenuItem(
                          value: sort,
                          checked: sort == _sort,
                          child: Text(sort.label),
                        ),
                    ],
                    child: SizedBox(
                      height: 46,
                      width: 65,
                      child: Padding(
                        padding: const EdgeInsets.only(left: 10),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            children: [
                              const Icon(Icons.swap_vert, size: 17),
                              const SizedBox(width: 4),
                              Text(_sort.label),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: _descending ? '改为升序' : '改为降序',
                    iconSize: 18,
                    icon: Icon(
                      _descending ? Icons.arrow_downward : Icons.arrow_upward,
                    ),
                    onPressed: () => setState(() {
                      _descending = !_descending;
                      _filter();
                    }),
                  ),
                ],
              ),
            ),
          ],
        ),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('用户')),
              ButtonSegment(value: true, label: Text('全部（含内核）')),
            ],
            showSelectedIcon: false,
            style: SegmentedButton.styleFrom(
              side: BorderSide.none,
              backgroundColor: codexSurface,
              selectedBackgroundColor: codexRaised,
              selectedForegroundColor: codexGreen,
            ),
            selected: {_includeKernel},
            onSelectionChanged: (selected) => setState(() {
              _includeKernel = selected.single;
              _filter();
            }),
          ),
        ),
      ],
    );
  }
}

String _percent(double? value) =>
    value == null ? '—' : '${value.toStringAsFixed(1)}%';

String _title(ServerProcessInfo p) => '${p.name} (${p.pid})';

class _Overview extends StatelessWidget {
  const _Overview(this.snapshot);
  final ServerProcessSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final rows = snapshot.processes;
    var running = 0, kernel = 0;
    ServerProcessInfo? peak;
    for (final p in rows) {
      if (p.state?.startsWith('R') ?? false) running++;
      if (p.kernel) kernel++;
      if ((p.cpuPercent ?? -1) > (peak?.cpuPercent ?? -1)) peak = p;
    }
    String load(double? n) => n?.toStringAsFixed(2) ?? '—';
    final text = Theme.of(context).textTheme;
    Widget stat(String label, String value, String note, {bool fit = false}) {
      return Expanded(
        child: Container(
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            color: codexSurface,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 5,
            children: [
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: text.labelMedium?.copyWith(color: codexMuted),
              ),
              SizedBox(
                height: 35,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(value, style: text.headlineSmall),
                ),
              ),
              Tooltip(
                message: note,
                child: SizedBox(
                  height: 20,
                  child: fit
                      ? FittedBox(
                          alignment: Alignment.centerLeft,
                          fit: BoxFit.scaleDown,
                          child: Text(note, style: text.bodySmall),
                        )
                      : Text(
                          note,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: text.bodySmall,
                        ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Row(
      spacing: 8,
      children: [
        stat(
          '进程',
          '${rows.length}${snapshot.truncated ? '+' : ''}',
          '$running 运行中 · $kernel 内核',
          fit: true,
        ),
        stat(
          '负载',
          load(snapshot.load1),
          '${load(snapshot.load5)} · ${load(snapshot.load15)}',
          fit: true,
        ),
        stat('最高 CPU', _percent(peak?.cpuPercent), peak?.name ?? '—'),
      ],
    );
  }
}

class _ProcessRow extends StatelessWidget {
  const _ProcessRow({
    super.key,
    required this.process,
    required this.first,
    required this.last,
    required this.onDetails,
    this.onSignal,
  });

  final ServerProcessInfo process;
  final bool first, last;
  final VoidCallback onDetails;
  final ValueChanged<ProcessSignal>? onSignal;

  @override
  Widget build(BuildContext context) {
    final p = process;
    final text = Theme.of(context).textTheme;
    final memory = [
      if (p.memoryPercent != null) _percent(p.memoryPercent),
      if (p.rssBytes != null) formatStatusBytes(p.rssBytes),
    ].join(' · ');
    final io = [
      if ((p.readBytesPerSecond ?? 0) >= 1024)
        '读 ${formatStatusRate(p.readBytesPerSecond)}',
      if ((p.writeBytesPerSecond ?? 0) >= 1024)
        '写 ${formatStatusRate(p.writeBytesPerSecond)}',
    ].join(' · ');
    Widget badge(String value, {bool cpu = false}) => Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        color: cpu ? codexRaised : null,
        border: Border.all(color: cpu ? codexRaised : codexBorder),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      child: Text(value, style: cpu ? text.labelMedium : text.bodySmall),
    );
    const radius = Radius.circular(16);
    return Material(
      color: codexSurface,
      borderRadius: BorderRadius.vertical(
        top: first ? radius : Radius.zero,
        bottom: last ? radius : Radius.zero,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onDetails,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 13),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _title(p),
                      style: text.titleSmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  PopupMenuButton<_Action>(
                    color: codexRaised,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                    icon: const Icon(Icons.more_horiz),
                    tooltip: '进程操作 ${p.pid}',
                    onSelected: (action) => switch (action) {
                      _Action.details => onDetails(),
                      _Action.term => onSignal?.call(ProcessSignal.term),
                      _Action.kill => onSignal?.call(ProcessSignal.kill),
                    },
                    itemBuilder: (_) => [
                      for (final action in _Action.values)
                        PopupMenuItem(
                          value: action,
                          enabled:
                              action == _Action.details || onSignal != null,
                          child: Row(
                            children: [
                              Icon(
                                action.icon,
                                color:
                                    action == _Action.details ||
                                        onSignal == null
                                    ? null
                                    : codexRed,
                              ),
                              const SizedBox(width: 10),
                              Flexible(
                                child: Text(
                                  action.label,
                                  style:
                                      action == _Action.details ||
                                          onSignal == null
                                      ? null
                                      : const TextStyle(color: codexRed),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ],
              ),
              Text(
                p.command.isEmpty ? '—' : p.command,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: text.bodySmall?.copyWith(fontFamily: 'monospace'),
              ),
              const SizedBox(height: 9),
              Row(
                children: [
                  Expanded(
                    flex: 4,
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 5,
                      children: [
                        badge('${_percent(p.cpuPercent)} CPU', cpu: true),
                        if (memory.isNotEmpty) badge(memory),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      p.user,
                      textAlign: TextAlign.end,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: text.bodySmall,
                    ),
                  ),
                ],
              ),
              if (io.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(io, style: text.bodySmall),
                ),
              const SizedBox(height: 12),
              if (!last) const Divider(height: 1, color: codexRaised),
            ],
          ),
        ),
      ),
    );
  }
}

enum _Action {
  details('详情', Icons.visibility_outlined),
  term('停止 (SIGTERM)', Icons.stop_rounded),
  kill('强制终止 (SIGKILL)', Icons.delete_outline);

  const _Action(this.label, this.icon);
  final String label;
  final IconData icon;
}

extension on ProcessSignal {
  String get action => switch (this) {
    ProcessSignal.term => '停止',
    ProcessSignal.kill => '强制终止',
    ProcessSignal.hup => '重新加载',
    ProcessSignal.stop => '暂停',
    ProcessSignal.cont => '恢复',
  };

  String get warning => switch (this) {
    ProcessSignal.term => '将发送 SIGTERM，请求进程退出。相关服务可能中断。',
    ProcessSignal.kill => '将发送 SIGKILL，立即终止进程。未保存的数据可能丢失，相关服务可能中断。',
    ProcessSignal.hup => '将发送 SIGHUP。部分进程会重新加载配置，其他进程可能直接退出。',
    ProcessSignal.stop => '将发送 SIGSTOP。进程将暂停执行，相关服务可能失去响应。',
    ProcessSignal.cont => '将发送 SIGCONT。暂停的进程将继续执行。',
  };

  Color get color => this == ProcessSignal.term || this == ProcessSignal.kill
      ? codexRed
      : codexAmber;
}

String _stateLabel(String? state) {
  if (state == null || state.isEmpty) return '—';
  final label = switch (state[0]) {
    'R' => '运行中',
    'S' => '休眠',
    'D' => '不可中断休眠',
    'T' => '已暂停',
    't' => '跟踪暂停',
    'I' => '空闲',
    'Z' => '僵尸进程',
    'X' => '已退出',
    _ => null,
  };
  return label == null ? state : '$label ($state)';
}

class _ProcessDetails extends StatelessWidget {
  const _ProcessDetails({required this.process, required this.canAct});

  final ServerProcessInfo process;
  final bool canAct;

  @override
  Widget build(BuildContext context) {
    final p = process;
    final text = Theme.of(context).textTheme;
    final facts = <String, String>{
      'PID / PPID': '${p.pid} / ${p.ppid ?? '—'}',
      '用户': p.user,
      '状态': _stateLabel(p.state),
      'CPU / 内存': '${_percent(p.cpuPercent)} / ${_percent(p.memoryPercent)}',
      'RSS / VSZ':
          '${formatStatusBytes(p.rssBytes)} / ${formatStatusBytes(p.virtualBytes)}',
      if (p.threads != null || p.nice != null)
        '线程 / Nice': '${p.threads ?? '—'} / ${p.nice ?? '—'}',
      if (p.elapsed != null) '运行时长': p.elapsed!,
      if (p.cpuTime != null) 'CPU 时间': p.cpuTime!,
      if (p.tty != null) '终端': p.tty!,
      if (p.readBytes != null || p.writeBytes != null)
        '累计读 / 写':
            '${formatStatusBytes(p.readBytes)} / ${formatStatusBytes(p.writeBytes)}',
      if (p.readBytesPerSecond != null || p.writeBytesPerSecond != null)
        '读 / 写速率':
            '${formatStatusRate(p.readBytesPerSecond)} / ${formatStatusRate(p.writeBytesPerSecond)}',
    };
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 9,
          children: [
            Text(_title(p), style: text.titleMedium),
            const Divider(height: 1, color: codexBorder),
            for (final entry in facts.entries)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 2,
                    child: Text(entry.key, style: text.bodySmall),
                  ),
                  Expanded(
                    flex: 3,
                    child: Text(entry.value, textAlign: TextAlign.end),
                  ),
                ],
              ),
            const Divider(height: 1, color: codexBorder),
            Row(
              children: [
                Expanded(child: Text('命令', style: text.titleSmall)),
                TextButton.icon(
                  onPressed: p.command.isEmpty
                      ? null
                      : () async {
                          await Clipboard.setData(
                            ClipboardData(text: p.command),
                          );
                        },
                  icon: const Icon(Icons.copy, size: 17),
                  label: const Text('复制命令'),
                ),
              ],
            ),
            SelectableText(
              p.command.isEmpty ? '—' : p.command,
              style: text.bodySmall?.copyWith(fontFamily: 'monospace'),
            ),
            if (canAct)
              Wrap(
                spacing: 6,
                children: [
                  for (final signal in ProcessSignal.values)
                    TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: signal.color,
                      ),
                      onPressed: () => Navigator.pop(context, signal),
                      child: Text(
                        '${signal.action} (SIG${signal.name.toUpperCase()})',
                      ),
                    ),
                ],
              )
            else
              Text('此进程当前不可操作。', style: text.bodySmall),
          ],
        ),
      ),
    );
  }
}
