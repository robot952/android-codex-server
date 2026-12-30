import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart' hide ConnectionState;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../agent/remote_version_catalog.dart';
import '../app/app_controller.dart';
import '../domain/models.dart';
import '../domain/thread_ordering.dart';
import '../platform/windows_local_server_client.dart';
import '../ssh/terminal_manager.dart';
import 'server_metrics_strip.dart';
import 'theme.dart';
import 'usage_history_screen.dart';
import 'version_network_field.dart';

class ThreadListScreen extends ConsumerStatefulWidget {
  const ThreadListScreen({super.key, this.now});

  final DateTime Function()? now;

  @override
  ConsumerState<ThreadListScreen> createState() => _ThreadListScreenState();
}

class _ThreadListScreenState extends ConsumerState<ThreadListScreen> {
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  Timer? _relativeTimeTimer;
  String? _requestedLane;

  @override
  void initState() {
    super.initState();
    _relativeTimeTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _relativeTimeTimer?.cancel();
    _searchController.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(appControllerProvider);
    final controller = ref.read(appControllerProvider.notifier);
    final profile = state.profiles
        .where((candidate) => candidate.id == state.selectedProfileId)
        .firstOrNull;
    final profileId = profile?.id;
    final terminalManager = ref.watch(terminalManagerProvider);
    final localWindows = profile != null && isLocalWindowsProfile(profile);
    final hostState =
        state.connectionStates[profileId] ?? const ConnectionState();
    final hostConnected = hostState.phase == ConnectionPhase.connected;
    final key = profileId == null
        ? null
        : AgentConnectionKey(profileId: profileId, agent: state.activeAgent);
    final agentState = key == null
        ? const ConnectionState()
        : state.agentConnectionStates[key] ?? const ConnectionState();
    final agentConnected = agentState.phase == ConnectionPhase.connected;
    final loading = key != null && state.agentLoadingStates[key] == true;
    AgentSetupState? setupFor(AgentKind agent) {
      if (profileId == null) return null;
      return state.agentSetupStates[AgentConnectionKey(
        profileId: profileId,
        agent: agent,
      )];
    }

    final sourceThreads = key == null
        ? const <AgentThread>[]
        : state.agentThreadLists[key] ?? const <AgentThread>[];
    final threads = visibleAgentThreads(
      sourceThreads,
      state.threadSearch,
      agentConnected: agentConnected,
    );
    final now = widget.now?.call() ?? DateTime.now();

    if (!_searchFocus.hasFocus &&
        _searchController.text != state.threadSearch) {
      _searchController.value = TextEditingValue(
        text: state.threadSearch,
        selection: TextSelection.collapsed(offset: state.threadSearch.length),
      );
    }
    _scheduleInitialConnection(
      hostConnected: hostConnected,
      key: key,
      phase: agentState.phase,
    );

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 64,
        title: InkWell(
          onTap: controller.backToServers,
          borderRadius: BorderRadius.circular(5),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Agent'),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: hostConnected ? codexGreen : codexMuted,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        profile?.name ?? '未选择服务器',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        actions: [
          IconButton(
            key: const ValueKey('thread-list-terminal'),
            tooltip: '终端',
            onPressed: hostConnected && !localWindows
                ? controller.openTerminal
                : null,
            icon: ListenableBuilder(
              listenable: terminalManager,
              builder: (context, _) => Icon(
                Icons.terminal,
                color:
                    terminalManager.stateFor(profileId ?? '')?.phase ==
                        TerminalPhase.connected
                    ? codexGreen
                    : null,
              ),
            ),
          ),
          IconButton(
            tooltip: '新建会话',
            onPressed: agentConnected && !loading && !state.submitting
                ? controller.createThread
                : null,
            icon: const Icon(Icons.add_comment_outlined),
          ),
          IconButton(
            tooltip: '设置',
            onPressed: () => _showThreadSettings(context, state, controller),
            icon: const Icon(Icons.settings),
          ),
          IconButton(
            key: const ValueKey('thread-list-file-manager'),
            tooltip: '文件管理',
            onPressed: hostConnected && !localWindows
                ? controller.showFileManager
                : null,
            icon: const Icon(Icons.folder_open),
          ),
          IconButton(
            tooltip: '切换服务器',
            onPressed: () => _showServerSwitcher(context, state, controller),
            icon: const Icon(Icons.dns),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 18, right: 18, bottom: 1),
              child: Row(
                children: [
                  Flexible(
                    child: ServerMetricsStrip(
                      metrics: profile == null
                          ? null
                          : state.serverMetrics[profile.id],
                      showResourceDetails: true,
                    ),
                  ),
                  if (!localWindows && profile != null)
                    IconButton(
                      key: const ValueKey('thread-list-server-status'),
                      tooltip: '更多服务器信息',
                      onPressed: hostConnected
                          ? controller.openServerStatus
                          : null,
                      icon: const Icon(Icons.insights_rounded),
                      iconSize: 19,
                      color: codexMuted,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(
                        width: 40,
                        height: 32,
                      ),
                      style: const ButtonStyle(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 7, 18, 7),
              child: _AgentSwitcher(
                activeAgent: state.activeAgent,
                enabled: hostConnected && !loading,
                setupFor: setupFor,
                connectionFor: (agent) =>
                    state.agentConnectionStates[AgentConnectionKey(
                      profileId: profileId ?? '',
                      agent: agent,
                    )],
                onSelect: controller.selectAgent,
                onResume: (agent) =>
                    _resumeAgentSetup(state.activeAgent, agent, controller),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: _ThreadSearchBox(
                controller: _searchController,
                focusNode: _searchFocus,
                enabled: agentConnected,
                onChanged: controller.setThreadSearch,
                onSubmitted: (_) => controller.refreshThreads(),
              ),
            ),
            Padding(
              key: const ValueKey('thread-list-header'),
              padding: const EdgeInsets.fromLTRB(18, 7, 18, 7),
              child: Row(
                children: [
                  Text(
                    state.threadSearch.trim().isEmpty ? '最近任务' : '搜索结果',
                    style: Theme.of(
                      context,
                    ).textTheme.labelLarge?.copyWith(color: codexMuted),
                  ),
                  const Spacer(),
                  Text(
                    controller.activeThreadListTotal?.toString() ?? '—',
                    key: const ValueKey('thread-list-total'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            Expanded(
              child: _ThreadListPullRefresh(
                key: ValueKey((key, state.threadSearch)),
                onRefresh: agentConnected
                    ? () => controller.refreshThreads(silent: true)
                    : null,
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  transitionBuilder: (child, animation) => FadeTransition(
                    opacity: animation,
                    child: SlideTransition(
                      position: Tween<Offset>(
                        begin: const Offset(0.05, 0),
                        end: Offset.zero,
                      ).animate(animation),
                      child: child,
                    ),
                  ),
                  child: _ThreadListBody(
                    key: ValueKey(key),
                    agent: state.activeAgent,
                    hostState: hostState,
                    connectionState: agentState,
                    loading: loading,
                    query: state.threadSearch,
                    threads: threads,
                    now: now,
                    diagnostic: state.diagnostic,
                    onRetry: controller.ensureActiveAgent,
                    onReconnect: profile == null
                        ? null
                        : () => controller.requestConnect(profile),
                    onOpen: controller.openThread,
                    hasMoreThreads: controller.activeThreadListHasMore,
                    onLoadMore: controller.loadMoreThreads,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _scheduleInitialConnection({
    required bool hostConnected,
    required AgentConnectionKey? key,
    required ConnectionPhase phase,
  }) {
    if (!hostConnected || key == null) {
      _requestedLane = null;
      return;
    }
    final lane = '${key.profileId}:${key.agent.name}';
    if (phase != ConnectionPhase.disconnected || _requestedLane == lane) return;
    _requestedLane = lane;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref.read(appControllerProvider.notifier).ensureActiveAgent();
      }
    });
  }

  void _resumeAgentSetup(
    AgentKind activeAgent,
    AgentKind targetAgent,
    AppController controller,
  ) {
    if (activeAgent == targetAgent) {
      controller.resumeRemoteSetup();
    } else {
      controller.selectAgent(targetAgent);
    }
  }
}

class _ThreadSearchBox extends StatelessWidget {
  const _ThreadSearchBox({
    required this.controller,
    required this.focusNode,
    required this.enabled,
    required this.onChanged,
    required this.onSubmitted,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool enabled;
  final ValueChanged<String> onChanged;
  final ValueChanged<String> onSubmitted;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: codexRaised,
        borderRadius: BorderRadius.circular(7),
      ),
      child: Row(
        children: [
          const Icon(Icons.search, size: 19, color: codexMuted),
          const SizedBox(width: 9),
          Expanded(
            child: TextField(
              controller: controller,
              focusNode: focusNode,
              enabled: enabled,
              maxLines: 1,
              textInputAction: TextInputAction.search,
              textAlignVertical: TextAlignVertical.center,
              cursorColor: codexText,
              style: Theme.of(context).textTheme.bodyMedium,
              onChanged: onChanged,
              onSubmitted: onSubmitted,
              decoration: InputDecoration(
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                disabledBorder: InputBorder.none,
                isCollapsed: true,
                hintText: '搜索最近任务',
                hintStyle: Theme.of(
                  context,
                ).textTheme.bodyMedium?.copyWith(color: codexMuted),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

void _showThreadSettings(
  BuildContext context,
  AppUiState state,
  AppController controller,
) {
  final profileId = state.selectedProfileId;
  final profile = state.profiles.firstWhereOrNull((p) => p.id == profileId);
  final activeKey = profileId == null
      ? null
      : AgentConnectionKey(profileId: profileId, agent: state.activeAgent);
  final activeSetupInProgress =
      activeKey != null &&
      state.agentSetupStates[activeKey]?.inProgress == true;
  showDialog<void>(
    context: context,
    builder: (_) => _ThreadSettingsDialog(
      agent: state.activeAgent,
      canSelectWorkspace: profileId != null && hostConnected(state, profileId),
      agentConnected:
          state
              .agentConnectionStates[AgentConnectionKey(
                profileId: state.selectedProfileId ?? '',
                agent: state.activeAgent,
              )]
              ?.phase ==
          ConnectionPhase.connected,
      canConfigureAgent: state.activeAgentCapabilities.globalSettings,
      onUsageHistory: () {
        Navigator.of(context).pop();
        showUsageHistory(context);
      },
      onSelectWorkspace: () {
        Navigator.of(context).pop();
        controller.showWorkspacePicker();
      },
      onConfigureAgent: () {
        Navigator.of(context).pop();
        controller.showAgentSettings();
      },
      showAgentVersion: true,
      agentVersionEnabled:
          profile != null &&
          hostConnected(state, profile.id) &&
          !activeSetupInProgress,
      onSelectAgentVersion: () {
        Navigator.of(context).pop();
        if (profile != null) {
          _showAgentVersionDialog(
            context,
            controller,
            profile,
            state.activeAgent,
          );
        }
      },
    ),
  );
}

bool hostConnected(AppUiState state, String profileId) =>
    state.connectionStates[profileId]?.phase == ConnectionPhase.connected;

void _showAgentVersionDialog(
  BuildContext context,
  AppController controller,
  ServerProfile profile,
  AgentKind agent,
) {
  showDialog<void>(
    context: context,
    builder: (_) => _AgentVersionDialog(
      profile: profile,
      agent: agent,
      controller: controller,
    ),
  ).whenComplete(() => controller.cancelVersionRefresh(profile.id, agent));
}

void _showServerSwitcher(
  BuildContext context,
  AppUiState state,
  AppController controller,
) {
  showDialog<void>(
    context: context,
    builder: (_) => _ServerSwitcherDialog(
      state: state,
      onSelect: (profile) {
        Navigator.of(context).pop();
        controller.selectProfile(profile.id);
      },
      onManage: () {
        Navigator.of(context).pop();
        controller.backToServers();
      },
    ),
  );
}

class _ThreadSettingsDialog extends StatelessWidget {
  const _ThreadSettingsDialog({
    required this.agent,
    required this.canSelectWorkspace,
    required this.agentConnected,
    required this.canConfigureAgent,
    required this.onSelectWorkspace,
    required this.onConfigureAgent,
    required this.showAgentVersion,
    required this.agentVersionEnabled,
    required this.onSelectAgentVersion,
    required this.onUsageHistory,
  });

  final AgentKind agent;
  final bool canSelectWorkspace;
  final bool agentConnected;
  final bool canConfigureAgent;
  final VoidCallback onSelectWorkspace;
  final VoidCallback onConfigureAgent;
  final bool showAgentVersion;
  final bool agentVersionEnabled;
  final VoidCallback onSelectAgentVersion;
  final VoidCallback onUsageHistory;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Material(
          color: codexRaised,
          borderRadius: BorderRadius.circular(8),
          clipBehavior: Clip.antiAlias,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 16, 18, 10),
                  child: Text(
                    '设置',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                _SettingsActionRow(
                  icon: Icons.folder,
                  title: '选择工作目录',
                  detail: '切换新会话默认使用的目录',
                  enabled: canSelectWorkspace,
                  onTap: onSelectWorkspace,
                ),
                _SettingsActionRow(
                  icon: Icons.settings,
                  title: '配置 ${agent.label}',
                  detail: '模型地址、API 密钥和代理',
                  enabled: agentConnected && canConfigureAgent,
                  onTap: onConfigureAgent,
                ),
                if (showAgentVersion)
                  _SettingsActionRow(
                    icon: Icons.system_update_alt,
                    title: '${agent.label} 版本',
                    detail: agentVersionEnabled
                        ? _versionActionDetail(agent)
                        : '运行时操作进行中，请稍后再试',
                    enabled: agentVersionEnabled,
                    onTap: onSelectAgentVersion,
                  ),
                _SettingsActionRow(
                  icon: Icons.bar_chart_outlined,
                  title: '消耗统计',
                  detail: '按请求查看 Token 和耗时',
                  enabled: true,
                  onTap: onUsageHistory,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AgentVersionDialog extends ConsumerStatefulWidget {
  const _AgentVersionDialog({
    required this.profile,
    required this.agent,
    required this.controller,
  });

  final ServerProfile profile;
  String get profileId => profile.id;
  final AgentKind agent;
  final AppController controller;

  @override
  ConsumerState<_AgentVersionDialog> createState() =>
      _AgentVersionDialogState();
}

class _AgentVersionDialogState extends ConsumerState<_AgentVersionDialog> {
  String? _selectedVersion;
  bool _saving = false;
  String? _error;
  late VersionNetwork _network;
  late String _proxy;

  @override
  void initState() {
    super.initState();
    _network = isLocalWindowsProfile(widget.profile)
        ? VersionNetwork.device
        : VersionNetwork.server;
    _proxy = widget.profile.proxyUrl;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _isCurrentProfile) _refresh();
    });
  }

  bool get _isCurrentProfile => ref
      .read(appControllerProvider)
      .profiles
      .any(
        (p) =>
            p.id == widget.profileId &&
            p.hasSameConnectionIdentity(widget.profile),
      );

  void _refresh() {
    FocusScope.of(context).unfocus();
    widget.controller.refreshAgentVersions(
      widget.profileId,
      widget.agent,
      network: _network,
      proxyUrl: _network == VersionNetwork.serverProxy ? _proxy : null,
    );
  }

  void _changeNetwork(VersionNetwork network) {
    setState(() => _network = network);
    if (network == VersionNetwork.serverProxy && _proxy.trim().isEmpty) {
      widget.controller.cancelVersionRefresh(widget.profileId, widget.agent);
      return;
    }
    _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(appControllerProvider);
    final profile = state.profiles.firstWhereOrNull(
      (candidate) => candidate.id == widget.profileId,
    );
    if (profile == null || !profile.hasSameConnectionIdentity(widget.profile)) {
      return AlertDialog(
        content: const Text('服务器配置已变化，请重新打开版本选择。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      );
    }
    final current = _profileAgentVersion(profile, widget.agent);
    final catalog = widget.controller.versionCatalogFor(
      widget.profileId,
      widget.agent,
    );
    final versions = <String>{
      current,
      ?_selectedVersion,
      ...catalog.versions,
    }.where((version) => version.trim().isNotEmpty).toList(growable: false);
    final selected = _selectedVersion ?? current;
    final loading = catalog.loading;
    final versionsError = catalog.error;
    final label = widget.agent.label;

    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      title: Row(
        children: [
          const Icon(Icons.system_update_alt),
          const SizedBox(width: 10),
          Expanded(child: Text('$label 版本')),
          IconButton(
            tooltip: '刷新版本列表',
            onPressed: loading || _saving ? null : _refresh,
            icon: loading
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
          ),
        ],
      ),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '当前配置：$label $current',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 6),
            Text(
              _versionDialogDetail(widget.agent),
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (widget.agent == AgentKind.codex && current == '0.171.0') ...[
              const SizedBox(height: 6),
              Text(
                '此版本未内置 GPT-6.3。需要六档思考强度和持续模式时，可选择 0.179.0 或 0.180.0。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 14),
            if (!isLocalWindowsProfile(profile)) ...[
              VersionNetworkField(
                network: _network,
                onChanged: _saving ? null : _changeNetwork,
              ),
              const SizedBox(height: 14),
            ],
            if (_network == VersionNetwork.serverProxy) ...[
              TextFormField(
                key: const ValueKey('version-proxy'),
                initialValue: _proxy,
                enabled: !_saving,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.search,
                obscureText: _proxy.contains('@'),
                autocorrect: false,
                enableSuggestions: false,
                onChanged: (value) {
                  setState(() => _proxy = value);
                  if (loading || versionsError != null) {
                    widget.controller.cancelVersionRefresh(
                      widget.profileId,
                      widget.agent,
                    );
                  }
                },
                onFieldSubmitted: (_) => _refresh(),
                decoration: InputDecoration(
                  labelText: '代理地址',
                  hintText: 'http://地址:端口',
                  helperText: '使用服务器可访问的 HTTP(S) 代理。临时修改仅用于查询版本。',
                  helperMaxLines: 4,
                  suffixIcon: IconButton(
                    tooltip: '通过代理获取版本',
                    icon: const Icon(Icons.arrow_forward),
                    onPressed: loading || _saving ? null : _refresh,
                  ),
                ),
              ),
              const SizedBox(height: 14),
            ],
            if (versionsError != null) ...[
              Text(
                versionsError,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              const SizedBox(height: 14),
            ],
            DropdownButtonFormField<String>(
              key: ValueKey('${widget.agent.name}-version-selector'),
              initialValue: selected,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '选择版本'),
              items: versions
                  .map(
                    (version) => DropdownMenuItem<String>(
                      value: version,
                      child: Text('$label $version'),
                    ),
                  )
                  .toList(growable: false),
              onChanged: _saving
                  ? null
                  : (value) => setState(() => _selectedVersion = value),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving || selected == current
              ? null
              : () async {
                  final navigator = Navigator.of(context);
                  setState(() {
                    _saving = true;
                    _error = null;
                  });
                  try {
                    await widget.controller.changeAgentVersion(
                      widget.profileId,
                      widget.agent,
                      selected,
                    );
                    if (mounted) navigator.pop();
                  } catch (error) {
                    if (mounted) {
                      setState(() {
                        _saving = false;
                        _error = error.toString();
                      });
                    }
                  }
                },
          child: _saving
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('应用版本'),
        ),
      ],
    );
  }
}

String _profileAgentVersion(ServerProfile profile, AgentKind agent) =>
    switch (agent) {
      AgentKind.codex => profile.codexVersion,
      AgentKind.openCode => profile.openCodeVersion,
      AgentKind.claudeCode => profile.claudeCodeVersion,
    };

String _versionActionDetail(AgentKind agent) => switch (agent) {
  AgentKind.codex => '升级或降级托管 Codex CLI',
  AgentKind.openCode => '升级或降级托管 OpenCode CLI',
  AgentKind.claudeCode => '安装或切换服务器上的 Claude Code 版本',
};

String _versionDialogDetail(AgentKind agent) => switch (agent) {
  AgentKind.codex => '只影响当前服务器托管的 Codex CLI，不会修改模型地址、API 密钥或历史对话。',
  AgentKind.openCode => '只影响当前服务器托管的 OpenCode CLI，不会修改模型地址、API 密钥或历史对话。',
  AgentKind.claudeCode => '安装或切换当前 SSH 用户的 Claude Code CLI；已有登录和配置会保留。',
};

class _SettingsActionRow extends StatelessWidget {
  const _SettingsActionRow({
    required this.icon,
    required this.title,
    required this.detail,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String detail;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1 : 0.38,
      child: InkWell(
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
          child: Row(
            children: [
              SizedBox(
                width: 34,
                height: 34,
                child: Icon(icon, size: 27, color: codexText),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: Theme.of(context).textTheme.bodyLarge),
                    Text(detail, style: Theme.of(context).textTheme.bodySmall),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ServerSwitcherDialog extends StatelessWidget {
  const _ServerSwitcherDialog({
    required this.state,
    required this.onSelect,
    required this.onManage,
  });

  final AppUiState state;
  final ValueChanged<ServerProfile> onSelect;
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    final connectedCount = state.connectionStates.values
        .where((connection) => connection.phase == ConnectionPhase.connected)
        .length;
    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440, maxHeight: 560),
        child: Material(
          color: codexRaised,
          borderRadius: BorderRadius.circular(8),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 8, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '切换服务器',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          Text(
                            '$connectedCount 台已连接',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  itemCount: state.profiles.length,
                  itemBuilder: (context, index) {
                    final profile = state.profiles[index];
                    final connected =
                        state.connectionStates[profile.id]?.phase ==
                        ConnectionPhase.connected;
                    final selected = profile.id == state.selectedProfileId;
                    return InkWell(
                      onTap: () => onSelect(profile),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 12,
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                color: connected
                                    ? codexGreen
                                    : codexMuted.withValues(alpha: 0.62),
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    profile.name.trim().isEmpty
                                        ? '未命名服务器'
                                        : profile.name.trim(),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  Text(
                                    '${profile.username.trim().isEmpty ? 'root' : profile.username}@${profile.host.trim().isEmpty ? '待配置' : profile.host}:${profile.port}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context).textTheme.bodySmall
                                        ?.copyWith(fontFamily: 'monospace'),
                                  ),
                                ],
                              ),
                            ),
                            if (selected) const Icon(Icons.check, size: 22),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              const Divider(height: 1),
              Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 3, 8, 5),
                  child: TextButton(
                    onPressed: onManage,
                    child: const Text('管理服务器'),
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

class _AgentSwitcher extends StatelessWidget {
  const _AgentSwitcher({
    required this.activeAgent,
    required this.enabled,
    required this.setupFor,
    required this.connectionFor,
    required this.onSelect,
    required this.onResume,
  });

  final AgentKind activeAgent;
  final bool enabled;
  final AgentSetupState? Function(AgentKind agent) setupFor;
  final ConnectionState? Function(AgentKind agent) connectionFor;
  final ValueChanged<AgentKind> onSelect;
  final ValueChanged<AgentKind> onResume;

  @override
  Widget build(BuildContext context) {
    const agents = AgentKind.values;
    final selectedIndex = agents
        .indexOf(activeAgent)
        .clamp(0, agents.length - 1);
    return SizedBox(
      height: 54,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: codexSurface,
          border: Border.all(color: codexBorder),
          borderRadius: BorderRadius.circular(10),
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final segmentWidth = constraints.maxWidth / agents.length;
            return Stack(
              children: [
                AnimatedAlign(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment(
                    agents.length == 1
                        ? 0
                        : -1 + (2 * selectedIndex / (agents.length - 1)),
                    0,
                  ),
                  child: SizedBox(
                    width: segmentWidth,
                    height: double.infinity,
                    child: Padding(
                      padding: const EdgeInsets.all(3),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: codexRaised,
                          border: Border.all(
                            color: codexGreen.withValues(alpha: 0.72),
                          ),
                          borderRadius: BorderRadius.circular(7),
                        ),
                      ),
                    ),
                  ),
                ),
                Row(
                  children: [
                    for (final agent in agents)
                      _AgentSegment(
                        agent: agent,
                        selected: activeAgent == agent,
                        enabled: enabled,
                        setup: setupFor(agent),
                        connection: connectionFor(agent),
                        onTap: () => onSelect(agent),
                        onResume: () => onResume(agent),
                      ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _AgentSegment extends StatelessWidget {
  const _AgentSegment({
    required this.agent,
    required this.selected,
    required this.enabled,
    required this.setup,
    required this.connection,
    required this.onTap,
    required this.onResume,
  });

  final AgentKind agent;
  final bool selected;
  final bool enabled;
  final AgentSetupState? setup;
  final ConnectionState? connection;
  final VoidCallback onTap;
  final VoidCallback onResume;

  @override
  Widget build(BuildContext context) {
    final install = setup;
    final canResume =
        enabled && install?.prompt != null && install?.minimized == true;
    final percent = install?.percent.clamp(0, 100) ?? 0;
    final progress = install?.inProgress == true
        ? (percent > 0 ? percent / 100 : null)
        : null;
    final failed =
        install != null &&
        !install.inProgress &&
        install.prompt != null &&
        install.progress.toLowerCase().contains('失败');
    final phase = connection?.phase;
    final statusColor = phase == ConnectionPhase.connected
        ? codexGreen
        : phase == ConnectionPhase.failed || failed
        ? codexRed
        : phase == ConnectionPhase.installing || install?.inProgress == true
        ? codexAmber
        : codexMuted.withValues(alpha: 0.62);

    final label = FittedBox(
      fit: BoxFit.scaleDown,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            key: ValueKey('agent-status-${agent.name}'),
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: statusColor,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 7),
          Text(
            agent.label,
            style: Theme.of(context).textTheme.bodyLarge?.copyWith(
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: selected ? codexText : codexMuted,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          if (install?.inProgress == true && progress != null) ...[
            const SizedBox(width: 7),
            Text(
              '$percent%',
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: codexGreen,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ],
      ),
    );
    if (install?.inProgress != true && !failed) {
      return Expanded(
        child: Semantics(
          selected: selected,
          child: InkWell(
            key: ValueKey('select-agent-${agent.name}'),
            onTap: enabled ? onTap : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Center(child: label),
            ),
          ),
        ),
      );
    }

    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(child: label),
        const SizedBox(height: 3),
        LinearProgressIndicator(
          value: failed ? 1 : progress,
          minHeight: 3,
          color: failed ? codexRed : codexGreen,
          backgroundColor: codexBorder,
          borderRadius: BorderRadius.circular(2),
        ),
      ],
    );
    return Expanded(
      child: Semantics(
        selected: selected,
        child: InkWell(
          key: ValueKey('resume-${agent.name}-setup'),
          onTap: canResume ? onResume : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
            child: content,
          ),
        ),
      ),
    );
  }
}

const double _threadRefreshTriggerExtent = 72;
const double _threadRefreshHoldExtent = 52;
const double _threadRefreshMaxExtent = 104;

class _ThreadListPullRefresh extends StatefulWidget {
  const _ThreadListPullRefresh({
    super.key,
    required this.onRefresh,
    required this.child,
  });

  final Future<void> Function()? onRefresh;
  final Widget child;

  @override
  State<_ThreadListPullRefresh> createState() => _ThreadListPullRefreshState();
}

class _ThreadListPullRefreshState extends State<_ThreadListPullRefresh> {
  int? _pointer;
  double? _lastPointerY;
  double _pulledExtent = 0;
  bool _atTop = true;
  bool _pullEligible = false;
  bool _refreshing = false;

  bool get _armed => _pulledExtent >= _threadRefreshTriggerExtent;

  void _handlePointerDown(PointerDownEvent event) {
    if (_pointer != null || _refreshing || widget.onRefresh == null) return;
    _pointer = event.pointer;
    _lastPointerY = event.position.dy;
    _pullEligible = _atTop;
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (_pointer != event.pointer || !_pullEligible || _refreshing) return;
    final lastY = _lastPointerY;
    _lastPointerY = event.position.dy;
    if (lastY == null) return;
    final delta = event.position.dy - lastY;
    if (delta == 0) return;
    final next = (_pulledExtent + delta * 0.52).clamp(
      0.0,
      _threadRefreshMaxExtent,
    );
    if (next == _pulledExtent) return;
    setState(() => _pulledExtent = next);
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (_pointer != event.pointer) return;
    final shouldRefresh = _armed && widget.onRefresh != null;
    _clearPointer();
    if (shouldRefresh) {
      setState(() {
        _refreshing = true;
        _pulledExtent = _threadRefreshHoldExtent;
      });
      unawaited(_runRefresh(widget.onRefresh!));
    } else if (_pulledExtent != 0) {
      setState(() => _pulledExtent = 0);
    }
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (_pointer != event.pointer) return;
    _clearPointer();
    if (_pulledExtent != 0) setState(() => _pulledExtent = 0);
  }

  void _clearPointer() {
    _pointer = null;
    _lastPointerY = null;
    _pullEligible = false;
  }

  bool _handleScroll(ScrollNotification notification) {
    if (notification.depth == 0 && !_refreshing && _pulledExtent == 0) {
      _atTop = notification.metrics.extentBefore <= 0.5;
    }
    return false;
  }

  Future<void> _runRefresh(Future<void> Function() refresh) async {
    try {
      await refresh();
    } finally {
      if (mounted) {
        setState(() {
          _refreshing = false;
          _pulledExtent = 0;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final dragging = _pointer != null;
    final label = _refreshing
        ? '正在刷新'
        : _armed
        ? '松开刷新'
        : '下拉刷新';
    return Listener(
      onPointerDown: _handlePointerDown,
      onPointerMove: _handlePointerMove,
      onPointerUp: _handlePointerUp,
      onPointerCancel: _handlePointerCancel,
      child: NotificationListener<ScrollNotification>(
        onNotification: _handleScroll,
        child: ClipRect(
          child: Stack(
            key: const ValueKey('thread-list-refresh'),
            children: [
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: _threadRefreshHoldExtent,
                child: Center(
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 120),
                    opacity: _pulledExtent > 10 ? 1 : 0,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_refreshing)
                          const SizedBox.square(
                            dimension: 17,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        else
                          AnimatedRotation(
                            duration: const Duration(milliseconds: 120),
                            turns: _armed ? 0.5 : 0,
                            child: const Icon(Icons.arrow_downward, size: 19),
                          ),
                        const SizedBox(width: 8),
                        Text(
                          label,
                          key: const ValueKey('thread-list-refresh-label'),
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Positioned.fill(
                child: AnimatedContainer(
                  key: const ValueKey('thread-list-panel'),
                  duration: dragging
                      ? Duration.zero
                      : const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  transform: Matrix4.translationValues(0, _pulledExtent, 0),
                  child: widget.child,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ThreadListBody extends StatefulWidget {
  const _ThreadListBody({
    super.key,
    required this.agent,
    required this.hostState,
    required this.connectionState,
    required this.loading,
    required this.query,
    required this.threads,
    required this.now,
    required this.diagnostic,
    required this.onRetry,
    required this.onReconnect,
    required this.onOpen,
    required this.hasMoreThreads,
    required this.onLoadMore,
  });

  final AgentKind agent;
  final ConnectionState hostState;
  bool get hostConnected => hostState.phase == ConnectionPhase.connected;
  final ConnectionState connectionState;
  final bool loading;
  final String query;
  final List<AgentThread> threads;
  final DateTime now;
  final String? diagnostic;
  final Future<void> Function() onRetry;
  final Future<void> Function()? onReconnect;
  final void Function(AgentThread thread) onOpen;
  final bool hasMoreThreads;
  final Future<void> Function() onLoadMore;

  @override
  State<_ThreadListBody> createState() => _ThreadListBodyState();
}

class _ThreadListBodyState extends State<_ThreadListBody> {
  bool _loadingMore = false;
  int _loadMoreRevision = 0;

  bool get _canLoadMore =>
      widget.hostConnected &&
      widget.connectionState.phase == ConnectionPhase.connected &&
      !widget.loading &&
      widget.hasMoreThreads &&
      !_loadingMore;

  @override
  void didUpdateWidget(covariant _ThreadListBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.agent != widget.agent || oldWidget.query != widget.query) {
      _loadMoreRevision++;
      _loadingMore = false;
    }
  }

  Future<void> _loadMore() async {
    if (!mounted || !_canLoadMore) return;
    final revision = ++_loadMoreRevision;
    setState(() => _loadingMore = true);
    try {
      await widget.onLoadMore();
    } finally {
      if (mounted && revision == _loadMoreRevision) {
        setState(() => _loadingMore = false);
      }
    }
  }

  Widget _buildLoadMore() => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Center(
      child: TextButton.icon(
        key: const ValueKey('thread-list-load-more'),
        onPressed: _canLoadMore ? _loadMore : null,
        icon: _loadingMore
            ? const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.expand_more, size: 18),
        label: Text(_loadingMore ? '加载中…' : '加载更多'),
      ),
    ),
  );

  bool _handleScroll(ScrollNotification notification) {
    final scrollingTowardEnd =
        notification is ScrollUpdateNotification &&
        (notification.scrollDelta ?? 0) > 0;
    if (scrollingTowardEnd &&
        notification.metrics.extentAfter < 240 &&
        _canLoadMore) {
      _loadMore();
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final agent = widget.agent;
    final hostConnected = widget.hostConnected;
    final connectionState = widget.connectionState;
    final loading = widget.loading;
    final query = widget.query;
    final threads = widget.threads;
    final now = widget.now;
    final diagnostic = widget.diagnostic;
    final onRetry = widget.onRetry;
    final onReconnect = widget.onReconnect;
    final onOpen = widget.onOpen;
    final failedState = hostConnected ? connectionState : widget.hostState;
    final failed = failedState.phase == ConnectionPhase.failed;
    final failureMessage = failed && failedState.message.trim().isNotEmpty
        ? failedState.message
        : hostConnected
        ? '${agent.label} 连接失败'
        : '服务器连接失败';
    final retry = IconButton.filledTonal(
      tooltip: hostConnected ? '重新连接 ${agent.label}' : '重新连接服务器',
      onPressed: hostConnected ? onRetry : onReconnect,
      icon: const Icon(Icons.refresh),
    );
    if (threads.isNotEmpty) {
      return NotificationListener<ScrollNotification>(
        onNotification: _handleScroll,
        child: Column(
          children: [
            if (loading) const LinearProgressIndicator(minHeight: 2),
            if (!failed && diagnostic != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 7, 16, 3),
                child: Text(
                  diagnostic,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
              ),
            Expanded(
              child: ListView.builder(
                key: const ValueKey('thread-list-scroll'),
                physics: const ClampingScrollPhysics(
                  parent: AlwaysScrollableScrollPhysics(),
                ),
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 16),
                itemCount:
                    threads.length +
                    (failed ? 1 : 0) +
                    (widget.hasMoreThreads || _loadingMore ? 1 : 0),
                itemBuilder: (context, index) {
                  if (failed && index == 0) {
                    return ListTile(
                      leading: Icon(
                        Icons.error_outline,
                        color: Theme.of(context).colorScheme.error,
                      ),
                      title: Text(failureMessage),
                      trailing: retry,
                    );
                  }
                  final threadIndex = failed ? index - 1 : index;
                  if (threadIndex == threads.length) {
                    return _buildLoadMore();
                  }
                  final thread = threads[threadIndex];
                  return _ThreadRow(
                    thread,
                    now: now,
                    onTap: () => onOpen(thread),
                  );
                },
              ),
            ),
          ],
        ),
      );
    }

    if (!failed &&
        hostConnected &&
        (loading || connectionState.phase == ConnectionPhase.connecting)) {
      return Column(
        children: [
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(strokeWidth: 2),
                  const SizedBox(height: 12),
                  Text(connectionState.message),
                ],
              ),
            ),
          ),
        ],
      );
    }

    final message = switch ((hostConnected, failed, query.trim().isNotEmpty)) {
      (_, true, _) => failureMessage,
      (false, _, _) => 'SSH 尚未连接',
      (_, _, true) => '没有匹配任务',
      _ => '暂无任务',
    };
    return Column(
      children: [
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final emptyState = Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        failed ? Icons.error_outline : Icons.terminal,
                        size: 30,
                        color: failed
                            ? Theme.of(context).colorScheme.error
                            : codexMuted,
                      ),
                      const SizedBox(height: 9),
                      Text(message, textAlign: TextAlign.center),
                      if (!failed && (widget.hasMoreThreads || _loadingMore))
                        _buildLoadMore(),
                      if ((!hostConnected && onReconnect != null) ||
                          (failed && hostConnected)) ...[
                        const SizedBox(height: 12),
                        retry,
                      ],
                    ],
                  ),
                ),
              );
              return ListView(
                key: const ValueKey('thread-list-scroll'),
                physics: const ClampingScrollPhysics(
                  parent: AlwaysScrollableScrollPhysics(),
                ),
                children: [
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: constraints.maxHeight,
                    ),
                    child: emptyState,
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

class _ThreadRow extends StatelessWidget {
  const _ThreadRow(this.thread, {required this.now, required this.onTap});

  final AgentThread thread;
  final DateTime now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final running = isAgentThreadRunning(thread);
    final updatedAt = threadUpdatedAtLabel(thread.updatedAt, now: now);
    return Column(
      children: [
        Material(
          color: running ? codexRaised : Colors.transparent,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 28,
                    height: 28,
                    child: Center(
                      child: running
                          ? const SizedBox.square(
                              dimension: 17,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: codexGreen,
                              ),
                            )
                          : const Icon(
                              Icons.terminal,
                              size: 17,
                              color: codexMuted,
                            ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(
                              child: Text(
                                thread.title.trim().isEmpty
                                    ? '未命名任务'
                                    : thread.title.trim(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodyLarge
                                    ?.copyWith(
                                      fontWeight: running
                                          ? FontWeight.w500
                                          : FontWeight.normal,
                                    ),
                              ),
                            ),
                            if (updatedAt != null) ...[
                              const SizedBox(width: 10),
                              Text(
                                updatedAt,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ],
                          ],
                        ),
                        if (thread.preview.trim().isNotEmpty) ...[
                          const SizedBox(height: 3),
                          Text(
                            thread.preview.trim(),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        ],
                        const SizedBox(height: 6),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            const Icon(
                              Icons.folder_open,
                              size: 14,
                              color: codexMuted,
                            ),
                            const SizedBox(width: 5),
                            Expanded(
                              child: Text(
                                thread.cwd.trim().isEmpty
                                    ? '未指定目录'
                                    : thread.cwd.trim(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(fontFamily: 'monospace'),
                              ),
                            ),
                            if (thread.source.trim().isNotEmpty) ...[
                              const SizedBox(width: 8),
                              const Icon(
                                Icons.code,
                                size: 13,
                                color: codexMuted,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                thread.source.trim(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        const Divider(height: 1, indent: 46, color: codexBorder),
      ],
    );
  }
}

List<AgentThread> visibleAgentThreads(
  List<AgentThread> threads,
  String query, {
  required bool agentConnected,
}) {
  // Preserve the last successful snapshot while a retained connection is
  // recovering. Actions remain disabled by [agentConnected], but returning
  // from the lock screen no longer turns a populated list into a misleading
  // "0 tasks" view.
  final _ = agentConnected;
  final normalized = query.trim().toLowerCase();
  return threadsByUpdatedAt(
    threads.where(
      (thread) =>
          normalized.isEmpty ||
          thread.title.toLowerCase().contains(normalized) ||
          thread.preview.toLowerCase().contains(normalized) ||
          thread.cwd.toLowerCase().contains(normalized),
    ),
  );
}

bool isAgentThreadRunning(AgentThread thread) {
  if (thread.activeTurnId?.isNotEmpty ?? false) return true;
  return switch (thread.status.toLowerCase()) {
    'active' || 'running' || 'working' || 'inprogress' || 'in_progress' => true,
    _ => false,
  };
}

String? threadUpdatedAtLabel(int value, {DateTime? now}) {
  if (value <= 0) return null;
  final millis = threadTimestampMillis(value);
  final current = now ?? DateTime.now();
  final deltaSeconds = current
      .difference(DateTime.fromMillisecondsSinceEpoch(millis))
      .inSeconds
      .clamp(0, 1 << 62);
  if (deltaSeconds < 60) return '刚刚';
  if (deltaSeconds < 3600) return '${deltaSeconds ~/ 60} 分钟';
  if (deltaSeconds < 86400) return '${deltaSeconds ~/ 3600} 小时';
  if (deltaSeconds < 604800) return '${deltaSeconds ~/ 86400} 天';
  if (deltaSeconds < 2592000) return '${deltaSeconds ~/ 604800} 周';
  return '${deltaSeconds ~/ 2592000} 个月';
}
