import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../agent/codex_global_settings.dart';
import '../domain/agent_provider_profile.dart';
import '../domain/model_catalog.dart'
    show
        claudeCodeAutoCompactWindowMax,
        claudeCodeAutoCompactWindowMin,
        effectiveReasoningEfforts;
import '../domain/models.dart';
import 'model_selection_presentation.dart' show selectedAgentModel;
import 'theme.dart';

typedef AgentSettingsTestCallback =
    void Function({
      required String baseUrl,
      required String apiKey,
      required String proxyUrl,
      required String testModel,
    });

typedef AgentSettingsFetchModelsCallback =
    Future<List<ApiModelOption>> Function({
      required String baseUrl,
      required String apiKey,
      required String proxyUrl,
    });

typedef AgentSettingsSaveCallback =
    void Function({
      required String baseUrl,
      required String apiKey,
      required String proxyUrl,
      required String defaultModel,
      required String defaultSubagentModel,
      required String defaultReasoningEffort,
      required String testModel,
      required String websocketPolicy,
      required bool preserveCurrentProvider,
      required int contextLimit,
    });

typedef AgentProviderProfilesLoadCallback =
    Future<List<AgentProviderProfile>> Function();
typedef AgentProviderProfileSaveCallback =
    Future<void> Function(AgentProviderProfile profile);
typedef AgentProviderProfileDeleteCallback =
    Future<void> Function(String profileId);
typedef AgentProviderProfileActivateCallback =
    Future<void> Function(AgentProviderProfile profile);

class AgentSettingsDialog extends StatefulWidget {
  const AgentSettingsDialog({
    required this.state,
    required this.onFetchModels,
    required this.onTest,
    required this.onSave,
    required this.onDismiss,
    required this.onLoadProfiles,
    required this.onSaveProfile,
    required this.onDeleteProfile,
    required this.onActivateProfile,
    super.key,
  });

  final AppUiState state;
  final AgentSettingsFetchModelsCallback onFetchModels;
  final AgentSettingsTestCallback onTest;
  final AgentSettingsSaveCallback onSave;
  final VoidCallback onDismiss;
  final AgentProviderProfilesLoadCallback onLoadProfiles;
  final AgentProviderProfileSaveCallback onSaveProfile;
  final AgentProviderProfileDeleteCallback onDeleteProfile;
  final AgentProviderProfileActivateCallback onActivateProfile;

  @override
  State<AgentSettingsDialog> createState() => _AgentSettingsDialogState();
}

class _AgentSettingsDialogState extends State<AgentSettingsDialog> {
  final _scrollController = ScrollController();
  late final TextEditingController _defaultModelController;
  late final TextEditingController _defaultSubagentModelController;
  late final TextEditingController _baseUrlController;
  late final TextEditingController _apiKeyController;
  late final TextEditingController _proxyUrlController;
  late final TextEditingController _testModelController;
  late final TextEditingController _contextLimitController;

  String _defaultReasoningEffort = '';
  String _websocketPolicy = codexWebSocketPolicyAuto;
  bool _apiKeyVisible = false;
  bool _testResultStale = false;
  String? _modelFetchTarget;
  List<AgentProviderProfile> _providerProfiles = const [];
  bool _providerProfilesLoading = true;
  bool _providerProfileBusy = false;
  String? _providerProfileError;
  int _providerProfilesLoadGeneration = 0;

  @override
  void initState() {
    super.initState();
    _defaultModelController = TextEditingController();
    _defaultSubagentModelController = TextEditingController();
    _baseUrlController = TextEditingController();
    _apiKeyController = TextEditingController();
    _proxyUrlController = TextEditingController();
    _testModelController = TextEditingController();
    _contextLimitController = TextEditingController();
    _applyRemoteSettings();
    _loadProviderProfiles();
    if (_testFeedback != null) _scrollToFeedback();
  }

  @override
  void didUpdateWidget(covariant AgentSettingsDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldAgent = oldWidget.state.activeAgent;
    final oldSettings = oldWidget.state.agentSettings;
    final oldSavedTestModel = _savedTestModel(oldWidget.state);
    final oldFeedback = _feedbackFor(oldWidget.state, stale: _testResultStale);
    final providerContextChanged =
        oldWidget.state.selectedProfileId != widget.state.selectedProfileId ||
        oldWidget.state.activeAgent != widget.state.activeAgent;

    if (oldAgent != widget.state.activeAgent ||
        oldSettings != widget.state.agentSettings) {
      _applyRemoteSettings();
      _apiKeyVisible = false;
      _testResultStale = false;
    } else if (oldSavedTestModel != _savedTestModel(widget.state)) {
      _testModelController.text = _initialTestModel(widget.state);
      _testResultStale = false;
    }

    if (providerContextChanged) _loadProviderProfiles();

    final feedback = _testFeedback;
    if (feedback != null && feedback != oldFeedback) _scrollToFeedback();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _defaultModelController.dispose();
    _defaultSubagentModelController.dispose();
    _baseUrlController.dispose();
    _apiKeyController.dispose();
    _proxyUrlController.dispose();
    _testModelController.dispose();
    _contextLimitController.dispose();
    super.dispose();
  }

  bool get _busy {
    final state = widget.state;
    return state.agentSettingsLoading ||
        state.agentSettingsSaving ||
        state.agentSettingsTesting ||
        _providerProfileBusy;
  }

  bool get _canDismiss {
    final state = widget.state;
    return !state.agentSettingsSaving &&
        !state.agentSettingsTesting &&
        !_providerProfileBusy;
  }

  String? get _testFeedback =>
      _feedbackFor(widget.state, stale: _testResultStale);

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final settings = state.agentSettings;
    final settingsReady = settings != null;
    final agent = state.activeAgent;
    final agentName = agent.label;
    final defaultProviderId = switch (agent) {
      AgentKind.codex => 'openai',
      AgentKind.claudeCode => 'anthropic',
      _ => 'custom-api',
    };
    final configuredProvider = settings?.modelProvider.trim();
    final customProviderInUse =
        settings != null &&
        configuredProvider != null &&
        configuredProvider != defaultProviderId;
    final preserveCurrentProvider = agent != AgentKind.openCode
        ? settingsReady
        : customProviderInUse &&
              _normalizedUrl(_baseUrlController.text) ==
                  _normalizedUrl(settings.baseUrl);

    return Positioned.fill(
      key: const ValueKey('agent-settings-overlay'),
      child: Semantics(
        container: true,
        scopesRoute: true,
        explicitChildNodes: true,
        label: '配置 $agentName',
        child: Stack(
          children: [
            ModalBarrier(
              dismissible: _canDismiss,
              onDismiss: _canDismiss ? widget.onDismiss : null,
              color: Colors.black.withValues(alpha: 0.58),
            ),
            Center(
              child: SafeArea(
                minimum: const EdgeInsets.all(16),
                child: Dialog(
                  insetPadding: EdgeInsets.zero,
                  clipBehavior: Clip.antiAlias,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 560,
                      maxHeight: 720,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _DialogHeading(agentName: agentName),
                        const Divider(height: 1),
                        Flexible(
                          child: Scrollbar(
                            controller: _scrollController,
                            child: SingleChildScrollView(
                              key: const ValueKey('agent-settings-scroll'),
                              controller: _scrollController,
                              keyboardDismissBehavior:
                                  ScrollViewKeyboardDismissBehavior.onDrag,
                              padding: const EdgeInsets.fromLTRB(
                                18,
                                16,
                                18,
                                18,
                              ),
                              child: state.agentSettingsLoading
                                  ? const _LoadingSettings()
                                  : Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        _providerProfilesSection(
                                          enabled:
                                              !_busy &&
                                              state.selectedProfileId != null,
                                        ),
                                        const SizedBox(height: 8),
                                        _SettingsForm(
                                          agent: agent,
                                          settings: settings,
                                          enabled: !_busy && settingsReady,
                                          customProviderInUse:
                                              customProviderInUse,
                                          preserveCurrentProvider:
                                              preserveCurrentProvider,
                                          defaultProviderId: defaultProviderId,
                                          defaultModelController:
                                              _defaultModelController,
                                          baseUrlController: _baseUrlController,
                                          apiKeyController: _apiKeyController,
                                          proxyUrlController:
                                              _proxyUrlController,
                                          testModelController:
                                              _testModelController,
                                          contextLimitController:
                                              _contextLimitController,
                                          defaultReasoningEffort:
                                              _defaultReasoningEffort,
                                          defaultSubagentModelController:
                                              _defaultSubagentModelController,
                                          onChangedDefaultSubagentModel:
                                              _markTestResultStale,
                                          onFetchDefaultSubagentModels:
                                              (anchorContext) => _fetchModels(
                                                anchorContext: anchorContext,
                                                controller:
                                                    _defaultSubagentModelController,
                                                target: 'default',
                                              ),
                                          reasoningOptions:
                                              agent == AgentKind.claudeCode
                                              ? <String>[
                                                  '',
                                                  ...effectiveReasoningEfforts(
                                                    selectedAgentModel(
                                                      state.models,
                                                      _defaultModelController
                                                          .text,
                                                    ),
                                                    agent,
                                                  ),
                                                ]
                                              : reasoningEffortOptions,
                                          websocketPolicy: _websocketPolicy,
                                          apiKeyVisible: _apiKeyVisible,
                                          testFeedback: _testFeedback,
                                          testSuccessful:
                                              !_testResultStale &&
                                              state
                                                      .agentSettingsTestResult
                                                      ?.successful ==
                                                  true,
                                          testing: state.agentSettingsTesting,
                                          modelsLoading:
                                              state.apiModelOptionsLoading,
                                          reasoningSettingsAvailable: state
                                              .activeAgentCapabilities
                                              .reasoningEffort,
                                          onDefaultReasoningEffortChanged:
                                              (value) {
                                                setState(() {
                                                  _defaultReasoningEffort =
                                                      value;
                                                });
                                              },
                                          onWebSocketPolicyChanged: (value) {
                                            setState(() {
                                              _websocketPolicy = value;
                                              _testResultStale = true;
                                            });
                                          },
                                          onApiKeyVisibilityChanged: () {
                                            setState(() {
                                              _apiKeyVisible = !_apiKeyVisible;
                                            });
                                          },
                                          onTestRelevantValueChanged:
                                              _markTestResultStale,
                                          onDefaultModelChanged: () {
                                            _validateClaudeEffort();
                                            _markTestResultStale();
                                          },
                                          onFetchDefaultModels:
                                              (anchorContext) => _fetchModels(
                                                anchorContext: anchorContext,
                                                controller:
                                                    _defaultModelController,
                                                target: 'default',
                                              ),
                                          onFetchTestModels: (anchorContext) =>
                                              _fetchModels(
                                                anchorContext: anchorContext,
                                                controller:
                                                    _testModelController,
                                                target: 'test',
                                              ),
                                          defaultModelsLoading:
                                              _modelFetchTarget == 'default',
                                          testModelsLoading:
                                              _modelFetchTarget == 'test',
                                          onTest: _testSettings,
                                        ),
                                      ],
                                    ),
                            ),
                          ),
                        ),
                        const Divider(height: 1),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                          child: Wrap(
                            alignment: WrapAlignment.end,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 6,
                            runSpacing: 4,
                            children: [
                              TextButton(
                                key: const ValueKey('agent-settings-dismiss'),
                                onPressed: _canDismiss
                                    ? widget.onDismiss
                                    : null,
                                child: const Text('取消'),
                              ),
                              FilledButton(
                                key: const ValueKey('agent-settings-save'),
                                onPressed: !_busy && settingsReady
                                    ? () => _confirmSave(
                                        preserveCurrentProvider:
                                            preserveCurrentProvider,
                                      )
                                    : null,
                                child: const Text('保存'),
                              ),
                            ],
                          ),
                        ),
                      ],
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

  Widget _providerProfilesSection({required bool enabled}) {
    final serverId = widget.state.selectedProfileId;
    final profiles = _providerProfiles
        .where(
          (profile) =>
              profile.serverProfileId == serverId &&
              profile.agent == widget.state.activeAgent,
        )
        .toList(growable: false);

    return ExpansionTile(
      key: const ValueKey('agent-settings-provider-profiles'),
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 8),
      title: Text('供应商配置${profiles.isEmpty ? '' : ' (${profiles.length})'}'),
      subtitle: const Text('保存常用的 API 地址、密钥和模型'),
      children: [
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            key: const ValueKey('provider-profile-add'),
            onPressed: enabled ? () => _editProviderProfile() : null,
            icon: const Icon(Icons.add),
            label: const Text('新增配置'),
          ),
        ),
        if (_providerProfilesLoading)
          const LinearProgressIndicator(minHeight: 2)
        else if (_providerProfileError != null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              _providerProfileError!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          )
        else if (profiles.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text('暂无已保存的供应商配置'),
            ),
          )
        else
          for (final profile in profiles)
            ListTile(
              key: ValueKey('provider-profile-${profile.id}'),
              contentPadding: EdgeInsets.zero,
              title: Text(
                profile.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                profile.defaultModel.isEmpty
                    ? profile.baseUrl
                    : '${profile.defaultModel} · ${profile.baseUrl}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Wrap(
                spacing: 0,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  IconButton(
                    tooltip: '编辑 ${profile.name}',
                    key: ValueKey('provider-profile-edit-${profile.id}'),
                    onPressed: enabled
                        ? () => _editProviderProfile(existing: profile)
                        : null,
                    icon: const Icon(Icons.edit_outlined),
                  ),
                  IconButton(
                    tooltip: '删除 ${profile.name}',
                    key: ValueKey('provider-profile-delete-${profile.id}'),
                    onPressed: enabled
                        ? () => _confirmDeleteProviderProfile(profile)
                        : null,
                    icon: const Icon(Icons.delete_outline),
                  ),
                  TextButton(
                    key: ValueKey('provider-profile-activate-${profile.id}'),
                    onPressed: enabled
                        ? () => _runProviderProfileOperation(
                            () => widget.onActivateProfile(profile),
                          )
                        : null,
                    child: Text(_providerProfileBusy ? '处理中' : '应用'),
                  ),
                ],
              ),
            ),
      ],
    );
  }

  Future<void> _loadProviderProfiles() async {
    final generation = ++_providerProfilesLoadGeneration;
    final serverId = widget.state.selectedProfileId;
    final agent = widget.state.activeAgent;
    if (serverId == null) {
      if (mounted) {
        setState(() {
          _providerProfiles = const [];
          _providerProfilesLoading = false;
          _providerProfileError = null;
        });
      }
      return;
    }

    if (mounted) {
      setState(() {
        _providerProfilesLoading = true;
        _providerProfileError = null;
      });
    }
    try {
      final profiles = await widget.onLoadProfiles();
      if (!mounted || generation != _providerProfilesLoadGeneration) return;
      setState(() {
        _providerProfiles = profiles
            .where(
              (profile) =>
                  profile.serverProfileId == serverId && profile.agent == agent,
            )
            .toList(growable: false);
        _providerProfilesLoading = false;
      });
    } catch (error) {
      if (!mounted || generation != _providerProfilesLoadGeneration) return;
      setState(() {
        _providerProfilesLoading = false;
        _providerProfileError = '读取供应商配置失败：$error';
      });
    }
  }

  Future<void> _editProviderProfile({AgentProviderProfile? existing}) async {
    final values = await showDialog<_ProviderProfileEditorValues>(
      context: context,
      builder: (_) => _ProviderProfileEditorDialog(
        existing: existing,
        defaultBaseUrl: _baseUrlController.text,
        defaultApiKey: _apiKeyController.text,
        defaultProxyUrl: _proxyUrlController.text,
        defaultModel: _defaultModelController.text,
        defaultSubagentModel: _defaultSubagentModelController.text,
      ),
    );
    if (values == null || !mounted) return;

    final state = widget.state;
    final serverId = state.selectedProfileId;
    if (serverId == null) return;
    final contextLimit = int.tryParse(_contextLimitController.text.trim()) ?? 0;
    final providerProfile =
        existing?.copyWith(
          name: values.name,
          baseUrl: values.baseUrl,
          apiKey: values.apiKey,
          proxyUrl: values.proxyUrl,
          defaultModel: values.defaultModel,
          defaultSubagentModel: values.defaultSubagentModel,
        ) ??
        AgentProviderProfile(
          id: const Uuid().v4(),
          serverProfileId: serverId,
          agent: state.activeAgent,
          name: values.name,
          baseUrl: values.baseUrl,
          apiKey: values.apiKey,
          proxyUrl: values.proxyUrl,
          defaultModel: values.defaultModel,
          defaultSubagentModel: values.defaultSubagentModel,
          defaultReasoningEffort: _defaultReasoningEffort,
          websocketPolicy: _websocketPolicy,
          contextWindowTokens: contextLimit > 0 ? contextLimit : 0,
          preserveCurrentProvider: _preserveCurrentProvider,
        );
    await _runProviderProfileOperation(
      () => widget.onSaveProfile(providerProfile),
    );
  }

  bool get _preserveCurrentProvider {
    final state = widget.state;
    final settings = state.agentSettings;
    if (state.activeAgent != AgentKind.openCode) return settings != null;
    if (settings == null) return false;
    final defaultProviderId = switch (state.activeAgent) {
      AgentKind.codex => 'openai',
      AgentKind.claudeCode => 'anthropic',
      _ => 'custom-api',
    };
    final configuredProvider = settings.modelProvider.trim();
    return configuredProvider.isNotEmpty &&
        configuredProvider != defaultProviderId &&
        _normalizedUrl(_baseUrlController.text) ==
            _normalizedUrl(settings.baseUrl);
  }

  Future<void> _confirmDeleteProviderProfile(
    AgentProviderProfile profile,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除供应商配置？'),
        content: Text('“${profile.name}”及其已保存的密钥将从本机删除。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('provider-profile-confirm-delete'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _runProviderProfileOperation(
      () => widget.onDeleteProfile(profile.id),
    );
  }

  Future<void> _runProviderProfileOperation(
    Future<void> Function() operation,
  ) async {
    if (_providerProfileBusy || !mounted) return;
    setState(() {
      _providerProfileBusy = true;
      _providerProfileError = null;
    });
    try {
      await operation();
      await _loadProviderProfiles();
    } catch (error) {
      if (mounted) {
        setState(() => _providerProfileError = '操作供应商配置失败：$error');
      }
    } finally {
      if (mounted) setState(() => _providerProfileBusy = false);
    }
  }

  void _applyRemoteSettings() {
    final settings = widget.state.agentSettings;
    _defaultModelController.text = settings?.model ?? '';
    _defaultSubagentModelController.text = settings?.subagentModel ?? '';
    _baseUrlController.text = settings?.baseUrl ?? '';
    _apiKeyController.text = settings?.apiKey ?? '';
    _proxyUrlController.text = settings?.proxyUrl ?? '';
    _defaultReasoningEffort = settings?.reasoningEffort ?? '';
    _websocketPolicy = settings?.websocketPolicy ?? codexWebSocketPolicyAuto;
    _testModelController.text = _initialTestModel(widget.state);
    _contextLimitController.text =
        settings?.contextWindowTokens != null &&
            settings!.contextWindowTokens > 0
        ? '${settings.contextWindowTokens}'
        : '';
  }

  void _markTestResultStale() {
    if (_testResultStale) {
      setState(() {});
    } else {
      setState(() => _testResultStale = true);
    }
  }

  void _validateClaudeEffort() {
    if (widget.state.activeAgent != AgentKind.claudeCode) return;
    final efforts = effectiveReasoningEfforts(
      selectedAgentModel(widget.state.models, _defaultModelController.text),
      widget.state.activeAgent,
    );
    if (!efforts.contains(_defaultReasoningEffort)) {
      _defaultReasoningEffort = '';
    }
  }

  void _testSettings() {
    if (_busy || widget.state.agentSettings == null) return;
    setState(() => _testResultStale = false);
    widget.onTest(
      baseUrl: _baseUrlController.text,
      apiKey: _apiKeyController.text,
      proxyUrl: _proxyUrlController.text,
      testModel: _testModelController.text,
    );
  }

  Future<void> _fetchModels({
    required BuildContext anchorContext,
    required TextEditingController controller,
    required String target,
  }) async {
    if (_busy ||
        widget.state.agentSettings == null ||
        widget.state.apiModelOptionsLoading ||
        _modelFetchTarget != null) {
      return;
    }
    FocusScope.of(context).unfocus();
    final buttonBox = anchorContext.findRenderObject() as RenderBox?;
    final overlayBox =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (buttonBox == null || overlayBox == null) return;
    final menuAnchor = Rect.fromLTWH(
      buttonBox.localToGlobal(Offset.zero, ancestor: overlayBox).dx,
      buttonBox.localToGlobal(Offset.zero, ancestor: overlayBox).dy +
          buttonBox.size.height,
      buttonBox.size.width,
      0,
    );
    final overlaySize = overlayBox.size;
    setState(() => _modelFetchTarget = target);
    final options = await widget.onFetchModels(
      baseUrl: _baseUrlController.text,
      apiKey: _apiKeyController.text,
      proxyUrl: _proxyUrlController.text,
    );
    if (!mounted) return;
    setState(() => _modelFetchTarget = null);
    if (options.isEmpty) {
      final message = widget.state.apiModelOptionsError?.trim();
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              message?.isNotEmpty == true ? message! : 'API 未返回可用模型',
            ),
          ),
        );
      return;
    }

    final selected = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(menuAnchor, Offset.zero & overlaySize),
      constraints: const BoxConstraints(maxHeight: 420, maxWidth: 360),
      items: options
          .map(
            (option) => PopupMenuItem<String>(
              key: ValueKey('agent-settings-model-option-${option.modelId}'),
              value: option.modelId,
              child: _ApiModelMenuItem(option: option),
            ),
          )
          .toList(),
    );
    if (!mounted || selected == null) return;
    setState(() {
      controller.text = selected;
      controller.selection = TextSelection.collapsed(offset: selected.length);
      if (target == 'default') _validateClaudeEffort();
      if (target == 'test') _testResultStale = true;
    });
  }

  Future<void> _confirmSave({required bool preserveCurrentProvider}) async {
    if (_busy || widget.state.agentSettings == null) return;
    // 取值必须在 CLI 接受的自动压缩窗口范围内，否则保存后不会生效；
    // 越界时本地就拦住，避免把无效值写进服务器 settings.json。
    final contextLimitText = _contextLimitController.text.trim();
    if (contextLimitText.isNotEmpty) {
      final parsed = int.tryParse(contextLimitText);
      if (parsed == null) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(const SnackBar(content: Text('上下文大小必须是整数')));
        return;
      }
      if (parsed != 0 &&
          (parsed < claudeCodeAutoCompactWindowMin ||
              parsed > claudeCodeAutoCompactWindowMax)) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(
                '上下文大小需要留空，或在 $claudeCodeAutoCompactWindowMin–'
                '$claudeCodeAutoCompactWindowMax 之间',
              ),
            ),
          );
        return;
      }
    }
    FocusScope.of(context).unfocus();
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('agent-settings-save-confirmation'),
        title: const Text('确认保存全局配置'),
        content: Text(
          widget.state.activeAgent == AgentKind.claudeCode
              ? '保存会更新此服务器用户的 Claude Code 全局配置，并重新连接 Claude Code。'
                    '留空或未修改的密钥保持不变；新密钥用于 API 认证。'
              : '保存会更新此服务器用户的 ${widget.state.activeAgent.label} 配置并断开当前连接。'
                    '已填写的 API 密钥会替换现有登录。',
        ),
        actions: [
          TextButton(
            key: const ValueKey('agent-settings-confirm-back'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('返回修改'),
          ),
          FilledButton(
            key: const ValueKey('agent-settings-confirm-save'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认保存'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;

    final remoteApiKey = widget.state.agentSettings?.apiKey ?? '';
    final enteredApiKey = _apiKeyController.text;
    final supportedClaudeEfforts = selectedAgentModel(
      widget.state.models,
      _defaultModelController.text,
    )?.efforts;
    final reasoningEffort =
        widget.state.activeAgent == AgentKind.claudeCode &&
            supportedClaudeEfforts?.contains(_defaultReasoningEffort) != true
        ? ''
        : _defaultReasoningEffort;
    final contextLimit = contextLimitText.isEmpty
        ? 0
        : int.tryParse(contextLimitText) ?? 0;
    widget.onSave(
      baseUrl: _baseUrlController.text,
      apiKey: preserveCurrentProvider && enteredApiKey == remoteApiKey
          ? ''
          : enteredApiKey,
      proxyUrl: _proxyUrlController.text,
      defaultModel: _defaultModelController.text,
      defaultSubagentModel: _defaultSubagentModelController.text,
      defaultReasoningEffort: reasoningEffort,
      testModel: _testModelController.text,
      websocketPolicy: _websocketPolicy,
      preserveCurrentProvider: preserveCurrentProvider,
      contextLimit: contextLimit,
    );
  }

  void _scrollToFeedback() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    });
  }
}

class _ProviderProfileEditorDialog extends StatefulWidget {
  const _ProviderProfileEditorDialog({
    this.existing,
    required this.defaultBaseUrl,
    required this.defaultApiKey,
    required this.defaultProxyUrl,
    required this.defaultModel,
    required this.defaultSubagentModel,
  });

  final AgentProviderProfile? existing;
  final String defaultBaseUrl;
  final String defaultApiKey;
  final String defaultProxyUrl;
  final String defaultModel;
  final String defaultSubagentModel;

  @override
  State<_ProviderProfileEditorDialog> createState() =>
      _ProviderProfileEditorDialogState();
}

class _ProviderProfileEditorDialogState
    extends State<_ProviderProfileEditorDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameController;
  late final TextEditingController _baseUrlController;
  late final TextEditingController _apiKeyController;
  late final TextEditingController _proxyUrlController;
  late final TextEditingController _modelController;
  late final TextEditingController _subagentModelController;
  bool _apiKeyVisible = false;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _nameController = TextEditingController(text: existing?.name ?? '');
    _baseUrlController = TextEditingController(
      text: existing?.baseUrl ?? widget.defaultBaseUrl,
    );
    _apiKeyController = TextEditingController(
      text: existing?.apiKey ?? widget.defaultApiKey,
    );
    _proxyUrlController = TextEditingController(
      text: existing?.proxyUrl ?? widget.defaultProxyUrl,
    );
    _modelController = TextEditingController(
      text: existing?.defaultModel ?? widget.defaultModel,
    );
    _subagentModelController = TextEditingController(
      text: existing?.defaultSubagentModel ?? widget.defaultSubagentModel,
    );
  }

  @override
  void dispose() {
    _nameController.dispose();
    _baseUrlController.dispose();
    _apiKeyController.dispose();
    _proxyUrlController.dispose();
    _modelController.dispose();
    _subagentModelController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.existing == null ? '新增供应商配置' : '编辑供应商配置'),
      content: Form(
        key: _formKey,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextFormField(
                key: const ValueKey('provider-profile-name'),
                controller: _nameController,
                autofocus: true,
                decoration: const InputDecoration(labelText: '名称'),
                validator: (value) =>
                    value == null || value.trim().isEmpty ? '请输入配置名称' : null,
              ),
              TextFormField(
                key: const ValueKey('provider-profile-base-url'),
                controller: _baseUrlController,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(labelText: 'API 地址'),
              ),
              TextFormField(
                key: const ValueKey('provider-profile-api-key'),
                controller: _apiKeyController,
                obscureText: !_apiKeyVisible,
                decoration: InputDecoration(
                  labelText: 'API Key',
                  suffixIcon: IconButton(
                    tooltip: _apiKeyVisible ? '隐藏密钥' : '显示密钥',
                    onPressed: () =>
                        setState(() => _apiKeyVisible = !_apiKeyVisible),
                    icon: Icon(
                      _apiKeyVisible
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                    ),
                  ),
                ),
              ),
              TextFormField(
                key: const ValueKey('provider-profile-proxy-url'),
                controller: _proxyUrlController,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(labelText: '下载/请求代理'),
              ),
              TextFormField(
                key: const ValueKey('provider-profile-model'),
                controller: _modelController,
                decoration: const InputDecoration(labelText: '默认模型'),
              ),
              TextFormField(
                key: const ValueKey('provider-profile-subagent-model'),
                controller: _subagentModelController,
                decoration: const InputDecoration(labelText: '子代理模型'),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('provider-profile-editor-save'),
          onPressed: _save,
          child: const Text('保存配置'),
        ),
      ],
    );
  }

  void _save() {
    if (_formKey.currentState?.validate() != true) return;
    Navigator.of(context).pop(
      _ProviderProfileEditorValues(
        name: _nameController.text.trim(),
        baseUrl: _baseUrlController.text.trim(),
        apiKey: _apiKeyController.text,
        proxyUrl: _proxyUrlController.text.trim(),
        defaultModel: _modelController.text.trim(),
        defaultSubagentModel: _subagentModelController.text.trim(),
      ),
    );
  }
}

@immutable
class _ProviderProfileEditorValues {
  const _ProviderProfileEditorValues({
    required this.name,
    required this.baseUrl,
    required this.apiKey,
    required this.proxyUrl,
    required this.defaultModel,
    required this.defaultSubagentModel,
  });

  final String name;
  final String baseUrl;
  final String apiKey;
  final String proxyUrl;
  final String defaultModel;
  final String defaultSubagentModel;
}

class _DialogHeading extends StatelessWidget {
  const _DialogHeading({required this.agentName});

  final String agentName;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 15, 14, 14),
      child: Row(
        children: [
          Icon(
            Icons.settings_outlined,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              '配置 $agentName',
              style: Theme.of(context).textTheme.titleLarge,
            ),
          ),
        ],
      ),
    );
  }
}

class _LoadingSettings extends StatelessWidget {
  const _LoadingSettings();

  @override
  Widget build(BuildContext context) {
    return const Row(
      key: ValueKey('agent-settings-loading'),
      children: [
        SizedBox.square(
          dimension: 19,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        SizedBox(width: 10),
        Expanded(child: Text('正在读取服务器上的全局配置')),
      ],
    );
  }
}

class _SettingsForm extends StatelessWidget {
  const _SettingsForm({
    required this.agent,
    required this.settings,
    required this.enabled,
    required this.customProviderInUse,
    required this.preserveCurrentProvider,
    required this.defaultProviderId,
    required this.defaultModelController,
    required this.defaultSubagentModelController,
    required this.onChangedDefaultSubagentModel,
    required this.onFetchDefaultSubagentModels,
    required this.baseUrlController,
    required this.apiKeyController,
    required this.proxyUrlController,
    required this.testModelController,
    required this.contextLimitController,
    required this.defaultReasoningEffort,
    required this.reasoningOptions,
    required this.websocketPolicy,
    required this.apiKeyVisible,
    required this.testFeedback,
    required this.testSuccessful,
    required this.testing,
    required this.modelsLoading,
    required this.reasoningSettingsAvailable,
    required this.onDefaultReasoningEffortChanged,
    required this.onWebSocketPolicyChanged,
    required this.onApiKeyVisibilityChanged,
    required this.onTestRelevantValueChanged,
    required this.onDefaultModelChanged,
    required this.onFetchDefaultModels,
    required this.onFetchTestModels,
    required this.defaultModelsLoading,
    required this.testModelsLoading,
    required this.onTest,
  });

  final AgentKind agent;
  final AgentGlobalSettings? settings;
  final bool enabled;
  final bool customProviderInUse;
  final bool preserveCurrentProvider;
  final String defaultProviderId;
  final TextEditingController defaultModelController;
  final TextEditingController defaultSubagentModelController;
  final VoidCallback onChangedDefaultSubagentModel;
  final ValueChanged<BuildContext> onFetchDefaultSubagentModels;
  final TextEditingController baseUrlController;
  final TextEditingController apiKeyController;
  final TextEditingController proxyUrlController;
  final TextEditingController testModelController;
  final TextEditingController contextLimitController;
  final String defaultReasoningEffort;
  final List<String> reasoningOptions;
  final String websocketPolicy;
  final bool apiKeyVisible;
  final String? testFeedback;
  final bool testSuccessful;
  final bool testing;
  final bool modelsLoading;
  final bool reasoningSettingsAvailable;
  final ValueChanged<String> onDefaultReasoningEffortChanged;
  final ValueChanged<String> onWebSocketPolicyChanged;
  final VoidCallback onApiKeyVisibilityChanged;
  final VoidCallback onTestRelevantValueChanged;
  final VoidCallback onDefaultModelChanged;
  final ValueChanged<BuildContext> onFetchDefaultModels;
  final ValueChanged<BuildContext> onFetchTestModels;
  final bool defaultModelsLoading;
  final bool testModelsLoading;
  final VoidCallback onTest;

  @override
  Widget build(BuildContext context) {
    final agentName = agent.label;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          agent == AgentKind.codex
              ? '这些设置作用于当前服务器用户的全部 Codex CLI、IDE 插件和本应用会话。'
              : '这些设置作用于当前服务器用户的 $agentName CLI 和本应用会话。',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 11),
        _CurrentSettingsPanel(
          agent: agent,
          settings: settings,
          defaultProviderId: defaultProviderId,
          customProviderInUse: customProviderInUse,
          preserveCurrentProvider: preserveCurrentProvider,
          reasoningSettingsAvailable: reasoningSettingsAvailable,
        ),
        const SizedBox(height: 11),
        TextField(
          key: const ValueKey('agent-settings-default-model'),
          controller: defaultModelController,
          enabled: enabled,
          autocorrect: false,
          enableSuggestions: false,
          scrollPadding: _fieldScrollPadding,
          onChanged: (_) => onDefaultModelChanged(),
          decoration: InputDecoration(
            labelText: '默认模型',
            hintText: _modelHint(agent),
            helperText: '留空使用 $agentName 默认模型；保存后对新会话生效',
            helperMaxLines: 3,
            suffixIcon: _FetchModelsButton(
              key: const ValueKey('agent-settings-fetch-default-models'),
              enabled: enabled && !modelsLoading,
              loading: defaultModelsLoading,
              onPressed: onFetchDefaultModels,
            ),
            suffixIconConstraints: const BoxConstraints(
              minHeight: 56,
              minWidth: 126,
            ),
          ),
        ),
        if (reasoningSettingsAvailable) ...[
          const SizedBox(height: 11),
          Text('默认思考强度', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 7),
          _ReasoningEffortSelector(
            value: defaultReasoningEffort,
            options: reasoningOptions,
            preserveUnknownValue: agent != AgentKind.claudeCode,
            enabled: enabled,
            onChanged: onDefaultReasoningEffortChanged,
          ),
          const SizedBox(height: 5),
          Text(
            agent == AgentKind.claudeCode
                ? '默认由 Claude Code 决定；可选档位以所选模型能力为准。'
                : '留空使用当前 Agent 的默认思考强度。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
        if (agent == AgentKind.claudeCode) ...[
          const SizedBox(height: 11),
          TextField(
            key: const ValueKey('agent-settings-default-subagent-model'),
            controller: defaultSubagentModelController,
            enabled: enabled,
            autocorrect: false,
            enableSuggestions: false,
            scrollPadding: _fieldScrollPadding,
            onChanged: (_) => onChangedDefaultSubagentModel(),
            decoration: InputDecoration(
              labelText: '默认子模型',
              hintText: '留空跟随主模型',
              helperText: '子 Agent 默认使用的模型；留空则跟随主模型。子 Agent 的思考强度始终跟随主模型。',
              helperMaxLines: 3,
              suffixIcon: _FetchModelsButton(
                key: const ValueKey(
                  'agent-settings-fetch-default-subagent-models',
                ),
                enabled: enabled && !modelsLoading,
                loading: defaultModelsLoading,
                onPressed: onFetchDefaultSubagentModels,
              ),
              suffixIconConstraints: const BoxConstraints(
                minHeight: 56,
                minWidth: 126,
              ),
            ),
          ),
        ],
        if (agent == AgentKind.codex && customProviderInUse) ...[
          const SizedBox(height: 11),
          Text('模型 API 传输', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 7),
          SegmentedButton<String>(
            key: const ValueKey('agent-settings-websocket-policy'),
            segments: const [
              ButtonSegment<String>(
                value: codexWebSocketPolicyAuto,
                label: Text('自动'),
              ),
              ButtonSegment<String>(
                value: codexWebSocketPolicyEnabled,
                label: Text('启用 WebSocket'),
              ),
              ButtonSegment<String>(
                value: codexWebSocketPolicyDisabled,
                label: Text('仅 HTTPS'),
              ),
            ],
            selected: {websocketPolicy},
            onSelectionChanged: enabled
                ? (selection) => onWebSocketPolicyChanged(selection.first)
                : null,
            showSelectedIcon: false,
          ),
          const SizedBox(height: 5),
          Text(
            '仅影响当前自定义 Provider；WebSocket 连接不稳定时可选择“仅 HTTPS”。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
        const SizedBox(height: 11),
        TextField(
          key: const ValueKey('agent-settings-base-url'),
          controller: baseUrlController,
          enabled: enabled,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: TextInputType.url,
          scrollPadding: _fieldScrollPadding,
          onChanged: (_) => onTestRelevantValueChanged(),
          decoration: InputDecoration(
            labelText: '模型 URL',
            hintText: agent == AgentKind.claudeCode
                ? 'https://api.anthropic.com'
                : 'https://api.openai.com/v1',
            helperText: switch (agent) {
              AgentKind.codex => '留空使用 Codex 默认 OpenAI 地址',
              AgentKind.claudeCode =>
                'Anthropic Messages 兼容地址；填写服务根地址，留空使用官方地址',
              _ => 'OpenAI 兼容地址；用于 OpenCode 的 Codex Remote Provider',
            },
            helperMaxLines: 3,
          ),
        ),
        const SizedBox(height: 11),
        TextField(
          key: const ValueKey('agent-settings-api-key'),
          controller: apiKeyController,
          enabled: enabled,
          autocorrect: false,
          enableSuggestions: false,
          obscureText: !apiKeyVisible,
          keyboardType: TextInputType.visiblePassword,
          scrollPadding: _fieldScrollPadding,
          onChanged: (_) => onTestRelevantValueChanged(),
          decoration: InputDecoration(
            labelText: 'API 密钥',
            helperText: agent == AgentKind.claudeCode
                ? settings?.hasStoredAuthentication == true
                      ? '服务器已有认证；留空或不修改将保留，填写新密钥用于 API 认证。'
                      : '留空保留服务器认证；密钥只在当前页面内存中使用。'
                : _apiKeySupportingText(settings),
            helperMaxLines: 3,
            suffixIcon: IconButton(
              key: const ValueKey('agent-settings-api-key-visibility'),
              tooltip: apiKeyVisible ? '隐藏 API 密钥' : '显示 API 密钥',
              onPressed: enabled ? onApiKeyVisibilityChanged : null,
              icon: Icon(
                apiKeyVisible ? Icons.visibility_off : Icons.visibility,
              ),
            ),
          ),
        ),
        const SizedBox(height: 11),
        TextField(
          key: const ValueKey('agent-settings-proxy-url'),
          controller: proxyUrlController,
          enabled: enabled,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: TextInputType.url,
          scrollPadding: _fieldScrollPadding,
          onChanged: (_) => onTestRelevantValueChanged(),
          decoration: InputDecoration(
            labelText: '$agentName 代理（可选）',
            hintText: 'http://127.0.0.1:7890',
            helperText: '支持 HTTP/HTTPS；留空会清除 $agentName 代理',
            helperMaxLines: 3,
          ),
        ),
        const SizedBox(height: 11),
        TextField(
          key: const ValueKey('agent-settings-context-limit'),
          controller: contextLimitController,
          enabled: enabled,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: TextInputType.number,
          scrollPadding: _fieldScrollPadding,
          onChanged: (_) => onTestRelevantValueChanged(),
          decoration: const InputDecoration(
            labelText: '上下文大小（tokens）',
            hintText: '200000',
            helperText: '留空使用模型默认值；填写后 CLI 在此阈值触发自动压缩，取值 100000–1000000',
            helperMaxLines: 2,
          ),
        ),
        const SizedBox(height: 11),
        TextField(
          key: const ValueKey('agent-settings-test-model'),
          controller: testModelController,
          enabled: enabled,
          autocorrect: false,
          enableSuggestions: false,
          scrollPadding: _fieldScrollPadding,
          onChanged: (_) => onTestRelevantValueChanged(),
          decoration: InputDecoration(
            labelText: '测试模型',
            hintText: _modelHint(agent),
            helperText: '保存后按当前服务器记住',
            helperMaxLines: 2,
            suffixIcon: _FetchModelsButton(
              key: const ValueKey('agent-settings-fetch-test-models'),
              enabled: enabled && !modelsLoading,
              loading: testModelsLoading,
              onPressed: onFetchTestModels,
            ),
            suffixIconConstraints: const BoxConstraints(
              minHeight: 56,
              minWidth: 126,
            ),
          ),
        ),
        const SizedBox(height: 11),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            key: const ValueKey('agent-settings-test'),
            onPressed: enabled ? onTest : null,
            icon: testing
                ? const SizedBox.square(
                    dimension: 17,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.network_check, size: 18),
            label: Text(testing ? '正在测试' : '测试 HTTP API'),
          ),
        ),
        if (testFeedback != null) ...[
          const SizedBox(height: 11),
          _TestFeedback(message: testFeedback!, successful: testSuccessful),
        ],
        const SizedBox(height: 11),
        Container(
          key: const ValueKey('agent-settings-save-note'),
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            color: codexSurface,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            agent == AgentKind.claudeCode
                ? '测试通过 Anthropic Messages 发送最小请求，不保存配置。保存后重新连接 Claude Code，SSH 连接保留。'
                : '测试不会保存或断开连接。保存后会断开当前服务器；修改 API 密钥才会替换该用户现有的 $agentName 登录。',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      ],
    );
  }
}

class _FetchModelsButton extends StatelessWidget {
  const _FetchModelsButton({
    required this.enabled,
    required this.loading,
    required this.onPressed,
    super.key,
  });

  final bool enabled;
  final bool loading;
  final ValueChanged<BuildContext> onPressed;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Builder(
        builder: (buttonContext) => TextButton.icon(
          onPressed: enabled && !loading
              ? () => onPressed(buttonContext)
              : null,
          icon: loading
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.refresh, size: 18),
          label: Text(loading ? '获取中' : '获取模型'),
        ),
      ),
    );
  }
}

class _ApiModelMenuItem extends StatelessWidget {
  const _ApiModelMenuItem({required this.option});

  final ApiModelOption option;

  @override
  Widget build(BuildContext context) {
    final displayName = option.displayName.trim();
    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 220, maxWidth: 320),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            displayName.isEmpty ? option.modelId : displayName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          if (displayName.isNotEmpty && displayName != option.modelId)
            Text(
              option.modelId,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
        ],
      ),
    );
  }
}

class _CurrentSettingsPanel extends StatelessWidget {
  const _CurrentSettingsPanel({
    required this.agent,
    required this.settings,
    required this.defaultProviderId,
    required this.customProviderInUse,
    required this.preserveCurrentProvider,
    required this.reasoningSettingsAvailable,
  });

  final AgentKind agent;
  final AgentGlobalSettings? settings;
  final String defaultProviderId;
  final bool customProviderInUse;
  final bool preserveCurrentProvider;
  final bool reasoningSettingsAvailable;

  @override
  Widget build(BuildContext context) {
    final provider = settings?.modelProvider.trim();
    final model = settings?.model.trim();
    return Container(
      key: const ValueKey('agent-settings-current-configuration'),
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: codexSurface,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('服务器当前配置', style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 4),
          Text(
            agent == AgentKind.claudeCode
                ? '协议：Anthropic Messages'
                : 'Provider：${provider?.isNotEmpty == true ? provider : defaultProviderId}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 4),
          Text(
            '默认模型：${model?.isNotEmpty == true ? model : '未配置，使用 ${agent.label} 默认值'}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (agent == AgentKind.claudeCode) ...[
            const SizedBox(height: 4),
            Text(
              '默认子模型：${settings?.subagentModel.trim().isNotEmpty == true ? settings!.subagentModel.trim() : '跟随主模型'}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          if (reasoningSettingsAvailable) ...[
            const SizedBox(height: 4),
            Text(
              '默认思考强度：${reasoningEffortLabel(settings?.reasoningEffort ?? '')}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          if (customProviderInUse && agent != AgentKind.claudeCode) ...[
            const SizedBox(height: 4),
            Text(
              agent == AgentKind.codex
                  ? '修改模型 URL 只会更新当前 Provider；Provider 名称保持不变。'
                  : preserveCurrentProvider
                  ? '当前使用自定义 Provider；保持模型 URL 不变会继续使用该 Provider。'
                  : '修改模型 URL 后会切换到 Codex Remote 管理的 OpenCode Provider。',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ReasoningEffortSelector extends StatelessWidget {
  const _ReasoningEffortSelector({
    required this.value,
    required this.options,
    required this.preserveUnknownValue,
    required this.enabled,
    required this.onChanged,
  });

  final String value;
  final List<String> options;
  final bool preserveUnknownValue;
  final bool enabled;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final availableOptions = options.toSet().toList();
    final unknownCurrentValue = !availableOptions.contains(value);
    if (unknownCurrentValue) {
      availableOptions.add(value);
    }
    return Container(
      decoration: BoxDecoration(
        color: codexSurface,
        border: Border.all(color: codexBorder),
        borderRadius: BorderRadius.circular(6),
      ),
      padding: const EdgeInsets.only(left: 12),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: const ValueKey('agent-settings-reasoning-effort'),
          value: value,
          isExpanded: true,
          borderRadius: BorderRadius.circular(6),
          dropdownColor: codexRaised,
          onChanged: enabled
              ? (selected) {
                  if (selected != null) onChanged(selected);
                }
              : null,
          items: availableOptions
              .map(
                (effort) => DropdownMenuItem<String>(
                  value: effort,
                  enabled: preserveUnknownValue || options.contains(effort),
                  child: Text(
                    !preserveUnknownValue && !options.contains(effort)
                        ? '服务器当前：${reasoningEffortLabel(effort)}（能力未知）'
                        : reasoningEffortLabel(effort),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              )
              .toList(),
        ),
      ),
    );
  }
}

class _TestFeedback extends StatelessWidget {
  const _TestFeedback({required this.message, required this.successful});

  final String message;
  final bool successful;

  @override
  Widget build(BuildContext context) {
    final accent = successful ? codexGreen : codexRed;
    return Container(
      key: const ValueKey('agent-settings-test-feedback'),
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.14),
        border: Border.all(color: accent.withValues(alpha: 0.5)),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(successful ? Icons.check : Icons.close, size: 18, color: accent),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              message,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: codexText),
            ),
          ),
        ],
      ),
    );
  }
}

const reasoningEffortOptions = <String>[
  '',
  'minimal',
  'low',
  'medium',
  'high',
  'xhigh',
];

String reasoningEffortLabel(String effort) => switch (effort) {
  '' => '默认（由 Agent 决定）',
  'persistent' => '持续',
  'minimal' => '极低',
  'low' => '低',
  'medium' => '中',
  'high' => '高',
  'xhigh' => '极高',
  'max' => '最高',
  _ => effort,
};

const _fieldScrollPadding = EdgeInsets.only(bottom: 140);

String _modelHint(AgentKind agent) => switch (agent) {
  AgentKind.codex => 'gpt-5.6-sol',
  AgentKind.claudeCode => 'claude-opus-5-5',
  _ => 'custom-api/model-id',
};

String _apiKeySupportingText(AgentGlobalSettings? settings) {
  if (settings?.apiKey.isNotEmpty == true) {
    return '已读取服务器 API 密钥，仅在当前设置页面的内存中保留。';
  }
  if (settings?.hasStoredAuthentication == true) {
    return '服务器使用非 API 密钥登录，无法显示密钥；填写可替换登录。';
  }
  return '留空不会创建或修改登录信息。';
}

String _initialTestModel(AppUiState state) {
  final saved = _savedTestModel(state);
  return saved.trim().isNotEmpty ? saved : state.agentSettings?.model ?? '';
}

String _savedTestModel(AppUiState state) {
  final selectedProfileId = state.selectedProfileId;
  if (selectedProfileId == null) return '';
  for (final profile in state.profiles) {
    if (profile.id == selectedProfileId) {
      return profile.modelSettings(state.activeAgent).testModel;
    }
  }
  return '';
}

String? _feedbackFor(AppUiState state, {required bool stale}) {
  if (!stale) {
    final result = state.agentSettingsTestResult;
    if (result != null) return result.message;
  }
  final error = state.agentSettingsError?.trim();
  return error?.isNotEmpty == true ? error : null;
}

String _normalizedUrl(String value) =>
    value.trim().replaceFirst(RegExp(r'/+$'), '');
