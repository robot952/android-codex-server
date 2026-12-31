import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../domain/server_storage.dart';
import 'server_detail_app_bar.dart';
import 'theme.dart';

/// Browses the last read-only survey. Search and tab changes are local.
class ServerStorageView extends StatefulWidget {
  const ServerStorageView({
    super.key,
    required this.hostName,
    required this.snapshot,
    required this.error,
    required this.loading,
    required this.intervalSeconds,
    required this.onIntervalChanged,
    required this.onRefresh,
    required this.onBack,
  });

  final String hostName;
  final ServerStorageSnapshot? snapshot;
  final String? error;
  final bool loading;
  final int intervalSeconds;
  final ValueChanged<int> onIntervalChanged;
  final Future<void> Function() onRefresh;
  final VoidCallback onBack;

  @override
  State<ServerStorageView> createState() => _ServerStorageViewState();
}

enum _Tab { disks, raid, zfs, maintenance }

enum _Filter {
  all,
  mounted,
  idle,
  luks,
  expandable;

  bool accepts(StorageDevice d) => switch (this) {
    all => true,
    mounted => d.mounted,
    idle => d.idle,
    luks => d.encrypted,
    expandable => d.expandable,
  };
}

class _ServerStorageViewState extends State<ServerStorageView> {
  _Tab _tab = _Tab.disks;
  _Filter _filter = _Filter.all;
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.snapshot;
    final text = Theme.of(context).textTheme;
    return Scaffold(
      appBar: serverDetailAppBar(
        context,
        title: '存储',
        icon: Icons.storage_rounded,
        hostName: widget.hostName,
        loading: widget.loading,
        intervalSeconds: widget.intervalSeconds,

        onRefresh: widget.onRefresh,
        onIntervalChanged: widget.onIntervalChanged,
        onBack: widget.onBack,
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
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 14,
                    children: [
                      if (widget.error case final error?)
                        Text(error, style: const TextStyle(color: codexAmber)),
                      if (s == null && widget.loading)
                        Center(child: Text('正在读取存储信息…', style: text.bodySmall)),
                      if (s != null) ...[
                        _Overview(s),
                        if (s.limited)
                          const Text(
                            '部分存储信息不可用，请检查主机工具和读取权限。',
                            style: TextStyle(color: codexAmber),
                          ),
                        _Segments(
                          selected: _tab,
                          labels: const {
                            _Tab.disks: '磁盘',
                            _Tab.raid: 'RAID',
                            _Tab.zfs: 'ZFS',
                            _Tab.maintenance: '维护',
                          },
                          onChanged: (tab) => setState(() => _tab = tab),
                        ),
                        if (_tab == _Tab.disks) ...[
                          TextField(
                            controller: _search,
                            autocorrect: false,
                            enableSuggestions: false,
                            onChanged: (_) => setState(() {}),
                            textInputAction: TextInputAction.search,
                            style: text.bodyMedium,
                            decoration: InputDecoration(
                              hintText: '按名称、型号、挂载点或文件系统筛选磁盘和卷',
                              hintMaxLines: 1,
                              prefixIcon: const Icon(Icons.search, size: 19),
                              suffixIcon: _search.text.isEmpty
                                  ? null
                                  : IconButton(
                                      tooltip: '清除筛选',
                                      icon: const Icon(Icons.close, size: 18),
                                      onPressed: () => setState(_search.clear),
                                    ),
                              enabledBorder: const OutlineInputBorder(
                                borderRadius: BorderRadius.all(
                                  Radius.circular(28),
                                ),
                                borderSide: BorderSide.none,
                              ),
                              focusedBorder: const OutlineInputBorder(
                                borderRadius: BorderRadius.all(
                                  Radius.circular(28),
                                ),
                                borderSide: BorderSide(color: codexAmber),
                              ),
                            ),
                          ),
                          _Segments(
                            selected: _filter,
                            labels: const {
                              _Filter.all: '全部',
                              _Filter.mounted: '已挂载',
                              _Filter.idle: '空闲',
                              _Filter.luks: 'LUKS',
                              _Filter.expandable: '可扩展',
                            },
                            onChanged: (filter) =>
                                setState(() => _filter = filter),
                          ),
                          if (_filter == _Filter.expandable)
                            Text(
                              '仅列出可能有扩展空间的文件系统，实际可扩展性需另行确认。',
                              style: text.bodySmall,
                            ),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
              if (s != null)
                switch (_tab) {
                  _Tab.disks => _devices(s),
                  _Tab.raid => _arrayList(s.raid),
                  _Tab.zfs => _poolList(s.zfs),
                  _Tab.maintenance => _maintenance(s),
                },
              const SliverToBoxAdapter(child: SizedBox(height: 24)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _devices(ServerStorageSnapshot snapshot) {
    final query = _search.text.trim().toLowerCase();
    bool matches(StorageDevice d) =>
        _filter.accepts(d) &&
        (query.isEmpty ||
            [
              d.name,
              d.path,
              d.model,
              d.mount,
              d.fsType,
              d.type,
              d.bus,
            ].nonNulls.any((s) => s.toLowerCase().contains(query)));
    final disks = snapshot.disks.where(matches).toList();
    final volumes = snapshot.volumes.where(matches).toList();
    if (disks.isEmpty && volumes.isEmpty) {
      return _empty(snapshot.devices.isEmpty ? '未读取到磁盘或卷' : '没有匹配的磁盘或卷');
    }
    return SliverMainAxisGroup(
      slivers: [
        if (disks.isNotEmpty) _deviceList('物理磁盘', disks),
        if (volumes.isNotEmpty) _deviceList('卷与分区', volumes),
      ],
    );
  }
}

class _Segments<T> extends StatelessWidget {
  const _Segments({
    required this.selected,
    required this.labels,
    required this.onChanged,
  });
  final T selected;
  final Map<T, String> labels;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) => Material(
    color: codexSurface,
    shape: const StadiumBorder(),
    child: Padding(
      padding: const EdgeInsets.all(3),
      child: Row(
        children: [
          for (final choice in labels.entries)
            Expanded(
              child: Semantics(
                button: true,
                selected: selected == choice.key,
                child: InkWell(
                  customBorder: const StadiumBorder(),
                  onTap: () => onChanged(choice.key),
                  child: Ink(
                    height: 38,
                    decoration: ShapeDecoration(
                      shape: const StadiumBorder(),
                      color: selected == choice.key
                          ? codexGreen.withValues(alpha: .14)
                          : null,
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        choice.value,
                        style: Theme.of(context).textTheme.labelLarge?.copyWith(
                          color: selected == choice.key
                              ? codexGreen
                              : codexText,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}

String _size(int? bytes) {
  if (bytes == null) return '—';
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB'];
  var value = bytes.toDouble();
  var n = 0;
  while (value >= 1024 && n < units.length - 1) {
    value /= 1024;
    n++;
  }
  return '${value.toStringAsFixed(n == 0 || value >= 100 ? 0 : 1)} ${units[n]}';
}

class _Overview extends StatelessWidget {
  const _Overview(this.s);
  final ServerStorageSnapshot s;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    Widget stat(String title, String value, String note) => Expanded(
      child: Container(
        decoration: BoxDecoration(
          color: codexSurface,
          borderRadius: BorderRadius.circular(16),
        ),
        padding: const EdgeInsets.all(11),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 4,
          children: [
            for (final (label, height, style) in [
              (title, 19.0, text.labelMedium?.copyWith(color: codexMuted)),
              (value, 35.0, text.headlineSmall),
              (note, 20.0, text.bodySmall),
            ])
              SizedBox(
                height: height,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(label, style: style),
                ),
              ),
          ],
        ),
      ),
    );
    final complete = s.raid != null && s.zfs != null;
    final count = (s.raid?.length ?? 0) + (s.zfs?.length ?? 0);
    final issue =
        (s.raid?.any((r) => r.degraded) ?? false) ||
        (s.zfs?.any((z) => z.health.toUpperCase() != 'ONLINE') ?? false);
    return Row(
      spacing: 8,
      children: [
        stat('磁盘', '${s.disks.length}', _size(s.totalBytes)),
        stat('已挂载', '${s.mountedCount}', '${s.idleCount} 空闲'),
        stat(
          'RAID / ZFS',
          complete || count > 0 ? '$count' : '—',
          issue
              ? '需检查'
              : !complete
              ? '信息不全'
              : count == 0
              ? '未配置'
              : '健康',
        ),
      ],
    );
  }
}

Widget _empty(String text) => SliverToBoxAdapter(
  child: Padding(
    padding: const EdgeInsets.all(24),
    child: Text(
      text,
      textAlign: TextAlign.center,
      style: const TextStyle(color: codexMuted),
    ),
  ),
);

Widget _deviceList(String title, List<StorageDevice> devices) => SliverPadding(
  padding: const EdgeInsets.fromLTRB(14, 18, 14, 0),
  sliver: SliverMainAxisGroup(
    slivers: [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              Text(
                '${devices.length}',
                style: const TextStyle(color: codexMuted),
              ),
            ],
          ),
        ),
      ),
      SliverList.builder(
        itemCount: devices.length,
        itemBuilder: (_, i) => _DeviceRow(
          devices[i],
          first: i == 0,
          last: i == devices.length - 1,
        ),
      ),
    ],
  ),
);

String? _medium(StorageDevice d) => switch (d.rotational) {
  true => 'HDD',
  false => 'SSD',
  null => null,
};

class _DeviceRow extends StatelessWidget {
  const _DeviceRow(this.d, {required this.first, required this.last});
  final StorageDevice d;
  final bool first, last;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final title = [d.name, ?d.model].join(' · ');
    final caption = [
      d.path,
      _size(d.sizeBytes),
      if (d.isDisk) ...[?d.bus?.toUpperCase(), ?_medium(d)],
      ?d.fsType,
      ?d.mount,
    ].join(' · ');
    final note = d.isDisk && d.partitionCount > 0
        ? '${d.partitionCount} 分区'
        : [
            if (d.usedBytes != null) '已用 ${_size(d.usedBytes)}',
            if (d.availableBytes != null) '可用 ${_size(d.availableBytes)}',
          ].join(' · ');
    void details() => showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _DeviceSheet(d),
    );
    Widget badge(String label, {Color? color}) => Container(
      padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 8),
      decoration: BoxDecoration(
        color: color?.withValues(alpha: .12),
        border: Border.all(color: color ?? codexBorder),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: text.labelMedium?.copyWith(color: color ?? codexMuted),
      ),
    );
    return Material(
      color: codexSurface,
      borderRadius: BorderRadius.vertical(
        top: first ? const Radius.circular(16) : Radius.zero,
        bottom: last ? const Radius.circular(16) : Radius.zero,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: details,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: text.titleMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '存储详情 ${d.name}',
                    onPressed: details,
                    icon: const Icon(Icons.more_horiz),
                  ),
                ],
              ),
              Text(
                caption,
                style: text.bodySmall,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 8),
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                runSpacing: 6,
                spacing: 8,
                children: [
                  Wrap(
                    spacing: 5,
                    runSpacing: 5,
                    children: [
                      if (d.system) badge('系统', color: codexBlue),
                      if (!d.isDisk) badge(d.type),
                      if (d.isDisk && d.mounted) badge('已挂载'),
                      if (d.idle) badge('空闲'),
                      if (d.encrypted) badge('LUKS'),
                      if (d.expandable) badge('扩展候选', color: codexGreen),
                      if (d.readOnly == true) badge('只读'),
                    ],
                  ),
                  if (note.isNotEmpty)
                    Text(
                      note,
                      style: text.bodySmall,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
              const SizedBox(height: 14),
              if (!last) const Divider(height: 1, color: codexRaised),
            ],
          ),
        ),
      ),
    );
  }
}

class _DeviceSheet extends StatelessWidget {
  const _DeviceSheet(this.d);
  final StorageDevice d;

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    child: SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          Text(d.name, style: Theme.of(context).textTheme.titleLarge),
          _Facts({
            '设备路径': d.path,
            '设备类型': d.type,
            '容量': _size(d.sizeBytes),
            '型号': ?d.model,
            '总线': ?d.bus?.toUpperCase(),
            if (d.isDisk) '介质': ?_medium(d),
            '父设备': ?d.parent,
            if (d.partitionCount > 0) '分区数': '${d.partitionCount}',
            '文件系统': ?d.fsType,
            '挂载点': ?d.mount,
            if (d.fsSizeBytes != null) '文件系统大小': _size(d.fsSizeBytes),
            if (d.usedBytes != null) '已用': _size(d.usedBytes),
            if (d.availableBytes != null) '可用': _size(d.availableBytes),
            if (d.readOnly != null) '访问': d.readOnly! ? '只读' : '可读写',
          }),
          if (d.expandable)
            const Text(
              '文件系统可能有扩展空间，需另行确认。',
              style: TextStyle(color: codexAmber),
            ),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            children: [
              for (final entry in {'复制设备路径': d.path, '复制挂载点': ?d.mount}.entries)
                TextButton.icon(
                  icon: const Icon(Icons.copy, size: 16),
                  label: Text(entry.key),
                  onPressed: () async {
                    try {
                      await Clipboard.setData(ClipboardData(text: entry.value));
                    } on PlatformException {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('复制失败，请长按选择内容。')),
                        );
                      }
                      return;
                    }
                    if (context.mounted &&
                        ModalRoute.isCurrentOf(context) == true) {
                      Navigator.pop(context);
                    }
                  },
                ),
            ],
          ),
        ],
      ),
    ),
  );
}

class _Facts extends StatelessWidget {
  const _Facts(this.items);
  final Map<String, String> items;

  @override
  Widget build(BuildContext context) => SelectionArea(
    child: Column(
      spacing: 8,
      children: [
        for (final item in items.entries)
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
              const SizedBox(width: 8),
              Expanded(
                flex: 3,
                child: Text(item.value, textAlign: TextAlign.end),
              ),
            ],
          ),
      ],
    ),
  );
}

Widget _infoCard(
  String title,
  Map<String, String> items, {
  bool warning = false,
}) => Container(
  margin: const EdgeInsets.fromLTRB(14, 14, 14, 0),
  padding: const EdgeInsets.all(16),
  decoration: BoxDecoration(
    color: codexSurface,
    borderRadius: BorderRadius.circular(16),
  ),
  child: Column(
    spacing: 12,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        title,
        style: TextStyle(
          fontWeight: FontWeight.w600,
          color: warning ? codexAmber : codexText,
        ),
      ),
      _Facts(items),
    ],
  ),
);

Widget _arrayList(List<StorageArray>? arrays) {
  if (arrays == null) return _empty('无法读取 RAID 状态，请检查 /proc/mdstat 和读取权限。');
  if (arrays.isEmpty) return _empty('未检测到软件 RAID 阵列');
  return SliverList.builder(
    itemCount: arrays.length,
    itemBuilder: (_, i) {
      final a = arrays[i];
      return _infoCard(a.name, {
        '级别': a.level,
        '状态': a.degraded ? '${a.state} · 需检查' : a.state,
        if (a.sizeBytes != null) '容量': _size(a.sizeBytes),
        if (a.members.isNotEmpty) '成员': a.members.join(' · '),
        '详情': ?a.detail,
      }, warning: a.degraded);
    },
  );
}

Widget _poolList(List<StoragePool>? pools) {
  if (pools == null) return _empty('无法读取 ZFS 状态，请检查 zpool 工具和读取权限。');
  if (pools.isEmpty) return _empty('未检测到 ZFS 存储池');
  return SliverList.builder(
    itemCount: pools.length,
    itemBuilder: (_, i) {
      final p = pools[i];
      return _infoCard(p.name, {
        '状态': p.health,
        '容量': _size(p.sizeBytes),
        '已用': _size(p.usedBytes),
        '可用': _size(p.availableBytes),
      }, warning: p.health.toUpperCase() != 'ONLINE');
    },
  );
}

Widget _maintenance(ServerStorageSnapshot s) {
  final timer = s.trimTimer;
  final candidates = s.devices.where((d) => d.expandable).map((d) => d.path);
  final full = s.devices.where(
    (d) =>
        d.fsSizeBytes != null &&
        d.fsSizeBytes! > 0 &&
        d.usedBytes != null &&
        d.usedBytes! >= d.fsSizeBytes! * .9,
  );
  return SliverList.list(
    children: [
      _infoCard('维护状态', {
        'fstrim.timer': timer ?? '未获取',
        '可用工具': s.tools.isEmpty ? '未检测到' : s.tools.join(' · '),
        '扩展候选': candidates.isEmpty ? '未检测到' : candidates.join(' · '),
      }),
      if (full.isNotEmpty)
        _infoCard('占用达到 90% 的文件系统', {
          for (final d in full)
            d.mount ?? d.path:
                '${_size(d.usedBytes)} / ${_size(d.fsSizeBytes)}',
        }, warning: true),
      const Padding(
        padding: EdgeInsets.all(18),
        child: Text(
          '这里只展示检查结果，未对磁盘或文件系统执行更改。',
          style: TextStyle(color: codexMuted),
        ),
      ),
    ],
  );
}
