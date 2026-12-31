import 'package:flutter/material.dart';

import '../domain/server_system.dart';
import 'server_detail_app_bar.dart';
import 'theme.dart';

/// Search, filters and detail sheets only ever read the current survey.
class ServerSystemView extends StatefulWidget {
  const ServerSystemView({
    super.key,
    required this.kind,
    required this.hostName,
    required this.snapshot,
    required this.error,
    required this.loading,
    required this.intervalSeconds,
    required this.onIntervalChanged,
    required this.onRefresh,
    required this.onBack,
    this.initialFilter,
  });

  final ServerSystemKind kind;
  final String hostName;
  final ServerSystemSnapshot? snapshot;
  final String? error;
  final bool loading;
  final int intervalSeconds;
  final ValueChanged<int> onIntervalChanged;
  final Future<void> Function() onRefresh;
  final VoidCallback onBack;
  final String? initialFilter;

  @override
  State<ServerSystemView> createState() => _ServerSystemViewState();
}

const _adminNote = '管理员按 UID 0 或 sudo、wheel 组成员估算，实际权限由主机配置决定。';
const _cronNote = '仅显示当前 SSH 用户的 crontab，已隐藏命令参数。';

enum _Filter {
  all('全部'),
  enabled('已启用', codexGreen),
  disabled('已停用'),
  running('运行中', codexGreen),
  failed('失败', codexRed),
  inactive('未活动'),
  other('其他'),
  admin('管理员', codexAmber),
  regular('普通', codexGreen),
  system('系统', codexBlue);

  const _Filter(this.label, [this.color = codexMuted]);
  final String label;
  final Color color;
}

class _Item {
  _Item(this.name, this.caption, this.filter, this.facts);
  final String name, caption;
  final _Filter filter;
  final Map<String, String> facts;
  late final String _keywords = [
    name,
    filter.label,
    caption,
    for (final value in facts.values)
      if (value != _cronNote && value != _adminNote) value,
  ].join(' ').toLowerCase();
  bool matches(String query) => query.isEmpty || _keywords.contains(query);
}

_Item _job(ServerJob job) {
  final state = job.enabled ? _Filter.enabled : _Filter.disabled;
  return _Item(job.name, '${job.schedule} · 第 ${job.line} 行', state, {
    '状态': state.label,
    '执行计划': job.schedule,
    '行号': '${job.line}',
    '来源': _cronNote,
  });
}

_Item _service(ServerService service) {
  final state = switch (service.active) {
    'failed' => _Filter.failed,
    'inactive' => _Filter.inactive,
    _ when service.sub == 'running' => _Filter.running,
    _ => _Filter.other,
  };
  return _Item(
    service.name,
    [
      service.active,
      if (service.active != service.sub) service.sub,
      if (service.exitCode != null) '退出码 ${service.exitCode}',
    ].join(' · '),
    state,
    {
      '加载状态': service.load,
      '活动状态': service.active,
      '子状态': service.sub,
      '退出码': service.exitCode?.toString() ?? '—',
    },
  );
}

/// /etc/group excludes primary membership. Index both sources once per sample.
List<_Item> _accounts(ServerSystemSnapshot s, bool groups) {
  if (groups) {
    final primary = <int, List<String>>{};
    for (final u in s.users) {
      (primary[u.gid] ??= []).add(u.name);
    }
    return s.groups.map((g) {
      final members = {...?primary[g.gid], ...g.members};
      return _Item(
        g.name,
        [
          'GID ${g.gid}',
          if (!s.truncated || members.isNotEmpty)
            '${members.length}${s.truncated ? '+' : ''} 名成员',
        ].join(' · '),
        _Filter.all,
        {
          'GID': '${g.gid}',
          '成员': members.isEmpty ? (s.truncated ? '—' : '无') : members.join('、'),
          if (s.truncated) '提示': '成员列表可能不完整。',
        },
      );
    }).toList();
  }

  final names = <int, String>{};
  final extra = <String, Set<String>>{};
  for (final g in s.groups) {
    names[g.gid] = g.name;
    for (final name in g.members) {
      (extra[name] ??= {}).add(g.name);
    }
  }
  return s.users.map((u) {
    final category = u.admin
        ? _Filter.admin
        : u.system
        ? _Filter.system
        : _Filter.regular;
    final primary = names[u.gid];
    final membership = <String>{?primary, ...?extra[u.name]};
    return _Item(
      u.name,
      [
        'UID ${u.uid}',
        'GID ${u.gid}',
        if (u.shell.isNotEmpty) u.shell,
      ].join(' · '),
      category,
      {
        '账户类型': category.label,
        'UID': '${u.uid}',
        '主组': primary == null ? 'GID ${u.gid}' : '$primary (GID ${u.gid})',
        '所属组': membership.isEmpty ? '—' : membership.join('、'),
        '主目录': u.home.isEmpty ? '—' : u.home,
        'Shell': u.shell.isEmpty ? '—' : u.shell,
        if (s.truncated) '提示': '所属组可能不完整。',
        if (u.admin) '权限说明': _adminNote,
      },
    );
  }).toList();
}

class _ServerSystemViewState extends State<ServerSystemView> {
  late final _search = TextEditingController(text: widget.initialFilter);
  bool _groups = false;
  _Filter _filter = _Filter.all;
  List<_Item> _items = const [];

  @override
  void initState() {
    super.initState();
    _index();
  }

  @override
  void didUpdateWidget(ServerSystemView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changed =
        widget.kind != oldWidget.kind || widget.hostName != oldWidget.hostName;
    if (changed || widget.initialFilter != oldWidget.initialFilter) {
      _groups = false;
      _filter = _Filter.all;
      _search.text = widget.initialFilter ?? '';
    }
    if (changed ||
        widget.snapshot != oldWidget.snapshot ||
        widget.initialFilter != oldWidget.initialFilter) {
      _index();
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _index() {
    final s = widget.snapshot;
    _items = s == null || s.kind != widget.kind
        ? const []
        : switch (s.kind) {
            ServerSystemKind.jobs => s.jobs.map(_job).toList(),
            ServerSystemKind.services => s.services.map(_service).toList(),
            ServerSystemKind.accounts => _accounts(s, _groups),
          };
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.snapshot;
    final text = Theme.of(context).textTheme;
    final (title, icon, hint, filters) = switch (widget.kind) {
      ServerSystemKind.jobs => (
        '定时任务',
        Icons.schedule,
        '按任务名、计划或行号筛选',
        const [_Filter.all, _Filter.enabled, _Filter.disabled],
      ),
      ServerSystemKind.services => (
        '服务',
        Icons.settings_applications_outlined,
        '按服务名、状态或退出码筛选',
        const [
          _Filter.all,
          _Filter.running,
          _Filter.failed,
          _Filter.inactive,
          _Filter.other,
        ],
      ),
      ServerSystemKind.accounts => (
        '用户与组',
        Icons.groups_outlined,
        _groups ? '按组名、GID 或成员筛选' : '按用户名、UID 或所属组筛选',
        const [_Filter.all, _Filter.admin, _Filter.regular, _Filter.system],
      ),
    };
    final query = _search.text.trim().toLowerCase();
    final rows = _items
        .where(
          (item) =>
              (_filter == _Filter.all || _filter == item.filter) &&
              item.matches(query),
        )
        .toList();
    final hasSnapshot = s != null && s.kind == widget.kind;
    return Scaffold(
      appBar: serverDetailAppBar(
        context,
        title: title,
        icon: icon,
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
          onRefresh: () async {
            if (!widget.loading) await widget.onRefresh();
          },
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            slivers: [
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
                  child: Column(
                    spacing: 12,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (widget.error case final error?)
                        Text(
                          hasSnapshot ? '$error 正在显示上次采样。' : error,
                          style: const TextStyle(color: codexAmber),
                        ),
                      if (!hasSnapshot && widget.error == null)
                        Text(
                          widget.loading ? '正在读取$title…' : '暂无$title数据',
                          style: text.bodySmall,
                          textAlign: TextAlign.center,
                        ),
                      if (hasSnapshot) ...[
                        if (s.truncated)
                          const Text(
                            '部分记录未能读取，仅展示已获取的数据。',
                            style: TextStyle(color: codexAmber),
                          ),
                        if (widget.kind == ServerSystemKind.accounts) ...[
                          SegmentedButton<bool>(
                            showSelectedIcon: false,
                            style: SegmentedButton.styleFrom(
                              backgroundColor: codexSurface,
                              selectedForegroundColor: codexGreen,
                              selectedBackgroundColor: codexGreen.withValues(
                                alpha: .14,
                              ),
                              side: BorderSide.none,
                            ),
                            segments: const [
                              ButtonSegment(value: false, label: Text('用户')),
                              ButtonSegment(value: true, label: Text('组')),
                            ],
                            selected: {_groups},
                            onSelectionChanged: (choice) => setState(() {
                              _groups = choice.single;
                              _filter = _Filter.all;
                              _search.clear();
                              _index();
                            }),
                          ),
                          if (!_groups) Text(_adminNote, style: text.bodySmall),
                        ],
                        if (widget.kind == ServerSystemKind.jobs)
                          Text(_cronNote, style: text.bodySmall),
                        TextField(
                          key: const ValueKey('server-system-search'),
                          controller: _search,
                          autocorrect: false,
                          enableSuggestions: false,
                          onChanged: (_) => setState(() {}),
                          textInputAction: TextInputAction.search,
                          style: text.bodyMedium,
                          decoration: InputDecoration(
                            hintText: hint,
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
                        if (!_groups)
                          Row(
                            spacing: 6,
                            children: [
                              for (final choice in filters)
                                _FilterCard(
                                  filter: choice,
                                  active: _filter == choice,
                                  count: choice == _Filter.all
                                      ? _items.length
                                      : _items
                                            .where(
                                              (item) => item.filter == choice,
                                            )
                                            .length,
                                  incomplete: s.truncated,
                                  onTap: () => setState(() => _filter = choice),
                                ),
                            ],
                          ),
                        if (rows.isEmpty)
                          Padding(
                            padding: const EdgeInsets.all(12),
                            child: Text(
                              _items.isNotEmpty
                                  ? '没有匹配的记录'
                                  : s.truncated
                                  ? '未读取到完整记录'
                                  : '暂无${_groups ? '组' : title}记录',
                              style: text.bodySmall,
                              textAlign: TextAlign.center,
                            ),
                          )
                        else
                          Text('已显示 ${rows.length} 项', style: text.bodySmall),
                      ],
                    ],
                  ),
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 24),
                sliver: SliverList.builder(
                  itemCount: rows.length,
                  itemBuilder: (_, i) => _ItemTile(
                    rows[i],
                    first: i == 0,
                    last: i == rows.length - 1,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FilterCard extends StatelessWidget {
  const _FilterCard({
    required this.filter,
    required this.count,
    required this.incomplete,
    required this.active,
    required this.onTap,
  });
  final _Filter filter;
  final int count;
  final bool incomplete, active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final color = active ? codexGreen : filter.color;
    return Expanded(
      child: Semantics(
        button: true,
        selected: active,
        child: Material(
          color: active ? codexGreen.withValues(alpha: .12) : codexSurface,
          borderRadius: BorderRadius.circular(13),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 5),
              child: Column(
                spacing: 4,
                children: [
                  SizedBox(
                    height: 19,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        filter.label,
                        style: text.labelMedium?.copyWith(color: color),
                      ),
                    ),
                  ),
                  SizedBox(
                    height: 27,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        incomplete ? (count > 0 ? '$count+' : '—') : '$count',
                        style: text.titleLarge,
                      ),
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
}

class _ItemTile extends StatelessWidget {
  const _ItemTile(this.item, {required this.first, required this.last});
  final _Item item;
  final bool first, last;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Material(
      color: codexSurface,
      borderRadius: BorderRadius.vertical(
        top: first ? const Radius.circular(16) : Radius.zero,
        bottom: last ? const Radius.circular(16) : Radius.zero,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => showModalBottomSheet<void>(
          context: context,
          useSafeArea: true,
          showDragHandle: true,
          isScrollControlled: true,
          builder: (_) => SafeArea(
            top: false,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 22),
              child: SelectionArea(
                child: Column(
                  spacing: 12,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(item.name, style: text.titleLarge),
                    for (final fact in item.facts.entries)
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            flex: 2,
                            child: Text(fact.key, style: text.bodySmall),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            flex: 4,
                            child: Text(fact.value, textAlign: TextAlign.end),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 15),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 13),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        spacing: 5,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.name,
                            style: text.titleMedium,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Wrap(
                            spacing: 8,
                            runSpacing: 3,
                            children: [
                              if (item.filter != _Filter.all)
                                Text(
                                  item.filter.label,
                                  style: text.labelMedium?.copyWith(
                                    color: item.filter.color,
                                  ),
                                ),
                              Text(
                                item.caption,
                                style: text.bodySmall,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const Icon(
                      Icons.chevron_right,
                      size: 20,
                      color: codexMuted,
                    ),
                  ],
                ),
              ),
              if (!last) const Divider(height: 1, color: codexRaised),
            ],
          ),
        ),
      ),
    );
  }
}
