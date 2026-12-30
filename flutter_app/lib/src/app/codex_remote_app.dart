import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../agent/codex_global_settings.dart';
import '../domain/models.dart';
import '../domain/models.dart' as domain;
import '../persistence/agent_provider_store.dart';
import '../platform/app_update_manager.dart';
import '../platform/background_connection_bridge.dart';
import '../platform/conversation_link_bridge.dart';
import '../platform/turn_completion_notifications.dart';
import '../ui/agent_settings_dialog.dart';
import '../ui/file_manager_screen.dart';
import '../ui/open_conversation_link.dart';
import '../ui/remote_setup_dialog.dart';
import '../ui/server_screen.dart';
import '../ui/server_status_screen.dart';
import '../ui/thread_list_screen.dart';
import '../ui/theme.dart';
import '../ui/terminal_screen.dart';
import '../ui/work_screen.dart';
import '../ui/workspace_picker_dialog.dart';
import 'app_controller.dart';

final _agentProviderStoreProvider = Provider<AgentProviderStore>(
  (ref) => SecureAgentProviderStore(),
);

SnackBar buildCodexConfigNoticeSnackBar(BuildContext context, String message) {
  return SnackBar(
    content: const Text('Codex 忽略了未识别的配置项。'),
    duration: const Duration(seconds: 3),
    // An action makes a Material SnackBar persistent unless explicitly disabled.
    persist: false,
    action: SnackBarAction(
      label: '详情',
      onPressed: () {
        if (!context.mounted) return;
        showDialog<void>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Codex 配置提示'),
            content: SingleChildScrollView(child: SelectableText(message)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('关闭'),
              ),
            ],
          ),
        );
      },
    ),
  );
}

class CodexRemoteApp extends ConsumerWidget {
  const CodexRemoteApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return MaterialApp(
      title: 'Agent',
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh', 'CN'),
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const [Locale('zh', 'CN')],
      theme: buildCodexTheme(),
      home: const _AppRoot(),
    );
  }
}

class _AppRoot extends ConsumerStatefulWidget {
  const _AppRoot();

  @override
  ConsumerState<_AppRoot> createState() => _AppRootState();
}

class _AppRootState extends ConsumerState<_AppRoot>
    with WidgetsBindingObserver {
  static const _foregroundMetricsRefreshInterval = Duration(seconds: 10);
  static const _backgroundMetricsRefreshInterval = Duration(minutes: 1);
  static const _backgroundMetricsMaxDuration = Duration(hours: 2);

  _AppNavigationTarget _previousTarget = const _AppNavigationTarget(
    AppScreen.servers,
    null,
    false,
  );
  AppLifecycleState _lifecycleState = AppLifecycleState.resumed;
  Timer? _metricsTimer;
  Timer? _backgroundMetricsTimer;
  Timer? _backgroundMetricsExpiryTimer;
  String? _metricsPollingKey;
  String? _backgroundMetricsPollingKey;
  bool _backgroundMetricsExpired = false;
  StreamSubscription<TurnCompletion>? _completionSubscription;
  StreamSubscription<String>? _configNoticeSubscription;
  StreamSubscription<CompletedThreadNavigation>? _navigationSubscription;
  final _conversationLinks = ConversationLinkBridge();
  String? _backgroundProtectionSignature;
  bool _notificationPermissionRequested = false;
  bool _backgroundShutdownRequested = false;
  String? _setupProxyKey;
  String _setupProxyDraft = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _lifecycleState =
        WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
    final controller = ref.read(appControllerProvider.notifier);
    controller.diagnosticLogger.info(
      'Lifecycle',
      'initial state=${_lifecycleState.name}',
    );
    _completionSubscription = controller.turnCompletions.listen(
      _handleTurnCompletion,
    );
    _listenForConfigNotices(controller);
    _navigationSubscription = turnCompletionNotifier.navigationEvents.listen(
      _handleCompletedThreadNavigation,
    );
    _conversationLinks.start((rawLink) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(handleConversationDeepLink(context, controller, rawLink));
        }
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    });
    backgroundConnectionBridge.registerHeartbeat(
      (heartbeat) async {
        // The native service is the single scheduler for transport heartbeats.
        // Run it while visible as well: having one scheduler avoids a built-in
        // dartssh2 ping racing this callback on the same SSH socket, and keeps
        // lifecycle transitions on the same transport path.
        final receivedAt = DateTime.now();
        final deliveryDelayMs = heartbeat.deliveryDelayMillis(receivedAt);
        final detail =
            'sequence=${heartbeat.sequence} '
            'lifecycle=${_lifecycleState.name} deliveryDelayMs=$deliveryDelayMs '
            'skippedBefore=${heartbeat.skippedBefore}';
        if (deliveryDelayMs > 15 * 1000) {
          controller.diagnosticLogger.warn(
            'Heartbeat',
            'received_late $detail',
          );
        }
        final startedAt = Stopwatch()..start();
        try {
          await controller.keepAliveRetainedConnections(
            heartbeatSequence: heartbeat.sequence,
          );
          if (startedAt.elapsed > const Duration(seconds: 5)) {
            controller.diagnosticLogger.warn(
              'Heartbeat',
              'completed_slow $detail elapsedMs=${startedAt.elapsedMilliseconds}',
            );
          }
        } catch (error, stack) {
          controller.diagnosticLogger.warn(
            'Heartbeat',
            'failed $detail elapsedMs=${startedAt.elapsedMilliseconds}',
            error,
            stack,
          );
          rethrow;
        }
      },
      onShutdown: () async {
        _backgroundShutdownRequested = true;
        // Save first even if closing a transport exceeds Android's exit budget.
        await controller.diagnosticLogger.flushSafely();
        try {
          await controller.shutdownForTaskRemoval();
        } finally {
          // Native destroys this engine when the shutdown callback completes.
          await controller.diagnosticLogger.flushSafely();
        }
      },
    );
    unawaited(turnCompletionNotifier.initialize());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final previous = _lifecycleState;
    _lifecycleState = state;
    final controller = ref.read(appControllerProvider.notifier);
    _listenForConfigNotices(controller);
    controller.diagnosticLogger.info(
      'Lifecycle',
      'state from=${previous.name} to=${state.name}',
    );
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(controller.diagnosticLogger.flushSafely());
    }
    final current = ref.read(appControllerProvider);
    _syncMetricsPolling(current);
    // Synchronize the foreground service at the lifecycle boundary as well as
    // during build. Android can pause the Activity before another frame is
    // produced, and that frame is the last opportunity to persist the exact
    // active SSH/Agent intent before the process is backgrounded.
    _syncBackgroundProtection(current, controller.backgroundConnectionIntent);
    if (state == AppLifecycleState.resumed) {
      unawaited(ref.read(appUpdateProvider.notifier).refreshAfterResume());
    }
  }

  @override
  void dispose() {
    _metricsTimer?.cancel();
    _backgroundMetricsTimer?.cancel();
    _backgroundMetricsExpiryTimer?.cancel();
    unawaited(_completionSubscription?.cancel());
    unawaited(_configNoticeSubscription?.cancel());
    unawaited(_navigationSubscription?.cancel());
    _conversationLinks.stop();
    backgroundConnectionBridge.unregisterHeartbeat();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _listenForConfigNotices(AppController controller) {
    if (_lifecycleState != AppLifecycleState.resumed) {
      unawaited(_configNoticeSubscription?.cancel());
      _configNoticeSubscription = null;
      return;
    }
    _configNoticeSubscription ??= controller.codexConfigNotices.listen((
      message,
    ) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(buildCodexConfigNoticeSnackBar(context, message));
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    });
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String?>(appControllerProvider.select((value) => value.error), (
      previous,
      next,
    ) {
      if (next == null || next == previous) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(next)));
        ref.read(appControllerProvider.notifier).clearError();
      });
    });
    final state = ref.watch(appControllerProvider);
    final backgroundIntent = ref
        .read(appControllerProvider.notifier)
        .backgroundConnectionIntent;
    final backgroundConnectionRequired =
        keepsAppAliveInBackground(state) || !backgroundIntent.isEmpty;
    _syncMetricsPolling(state);
    _syncBackgroundProtection(state, backgroundIntent);
    final target = _pageFor(state.screen);
    final navigationTarget = _AppNavigationTarget.fromState(state);
    if (_previousTarget.animationKey != navigationTarget.animationKey) {
      ref
          .read(appControllerProvider.notifier)
          .diagnosticLogger
          .info(
            'Navigation',
            'screen=${navigationTarget.screen.name} '
                'profile=${state.selectedProfileId ?? 'none'} '
                'thread=${navigationTarget.threadId ?? 'none'}',
          );
    }
    final forward = _movesForward(_previousTarget, navigationTarget);
    _previousTarget = navigationTarget;
    _syncSetupProxyDraft(state);

    if (state.loading && state.profiles.isEmpty) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }
    return PopScope(
      canPop:
          state.remoteSetup == null &&
          !state.agentSettingsVisible &&
          !state.workspacePickerVisible &&
          state.screen == AppScreen.servers &&
          !backgroundConnectionRequired,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        final controller = ref.read(appControllerProvider.notifier);
        if (state.remoteSetup != null) {
          if (state.setupInProgress) {
            controller.minimizeRemoteSetup();
          } else {
            controller.cancelRemoteSetup();
          }
        } else if (state.agentSettingsVisible) {
          controller.dismissAgentSettings();
        } else if (state.workspacePickerVisible) {
          controller.dismissWorkspacePicker();
        } else {
          switch (state.screen) {
            case AppScreen.work:
              controller.backToThreadList();
            case AppScreen.agentWork:
              controller.backFromSubAgentThread();
            case AppScreen.fileManager:
              controller.browseFileManagerParent();
            case AppScreen.serverStatus:
              controller.closeServerStatus();
            case AppScreen.terminal:
              ref.read(terminalManagerProvider).hide();
              controller.closeTerminal();
            case AppScreen.threads:
              controller.backToServers();
            case AppScreen.servers:
              if (backgroundConnectionRequired) {
                unawaited(backgroundConnectionBridge.moveTaskToBackground());
              }
          }
        }
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 230),
            reverseDuration: const Duration(milliseconds: 190),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, animation) {
              final offset = Tween<Offset>(
                begin: Offset(forward ? 0.08 : -0.08, 0),
                end: Offset.zero,
              ).animate(animation);
              return FadeTransition(
                opacity: animation,
                child: SlideTransition(position: offset, child: child),
              );
            },
            child: KeyedSubtree(
              key: ValueKey(navigationTarget.animationKey),
              child: target,
            ),
          ),
          if (state.workspacePickerVisible)
            WorkspacePickerDialog(
              state: state,
              onBrowse: ref
                  .read(appControllerProvider.notifier)
                  .browseWorkspace,
              onConfirm: ref
                  .read(appControllerProvider.notifier)
                  .confirmWorkspace,
              onDismiss: ref
                  .read(appControllerProvider.notifier)
                  .dismissWorkspacePicker,
            ),
          if (state.agentSettingsVisible)
            AgentSettingsDialog(
              state: state,
              onFetchModels: ref
                  .read(appControllerProvider.notifier)
                  .fetchApiModelOptions,
              onTest: ref
                  .read(appControllerProvider.notifier)
                  .testAgentSettings,
              onSave: ref
                  .read(appControllerProvider.notifier)
                  .saveAgentSettings,
              onLoadProfiles: () => ref
                  .read(_agentProviderStoreProvider)
                  .loadAll(
                    serverProfileId: state.selectedProfileId,
                    agent: state.activeAgent,
                  ),
              onSaveProfile: ref.read(_agentProviderStoreProvider).save,
              onDeleteProfile: (id) async {
                final serverProfileId = state.selectedProfileId;
                if (serverProfileId == null) {
                  throw StateError('未选择服务器');
                }
                await ref
                    .read(_agentProviderStoreProvider)
                    .delete(
                      serverProfileId: serverProfileId,
                      agent: state.activeAgent,
                      id: id,
                    );
              },
              onActivateProfile: (profile) async {
                final currentState = ref.read(appControllerProvider);
                if (currentState.selectedProfileId != profile.serverProfileId ||
                    currentState.activeAgent != profile.agent) {
                  throw StateError('服务器或 Agent 已切换，请重新选择供应商配置');
                }
                await ref
                    .read(appControllerProvider.notifier)
                    .saveAgentSettings(
                      baseUrl: profile.baseUrl,
                      apiKey: profile.apiKey,
                      proxyUrl: profile.proxyUrl,
                      defaultModel: profile.defaultModel,
                      defaultSubagentModel: profile.defaultSubagentModel,
                      defaultReasoningEffort: profile.defaultReasoningEffort,
                      testModel: profile.defaultModel,
                      websocketPolicy:
                          profile.websocketPolicy ?? codexWebSocketPolicyAuto,
                      preserveCurrentProvider: profile.preserveCurrentProvider,
                      contextLimit: profile.contextWindowTokens,
                    );
              },
              onDismiss: ref
                  .read(appControllerProvider.notifier)
                  .dismissAgentSettings,
            ),
          if (state.remoteSetup != null)
            RemoteSetupDialog(
              state: state,
              proxyUrl: _setupProxyDraft,
              onProxyChanged: (value) => _setupProxyDraft = value,
              onInstall: () => unawaited(
                ref
                    .read(appControllerProvider.notifier)
                    .installRemoteSetup(_setupProxyDraft),
              ),
              onCancel: ref
                  .read(appControllerProvider.notifier)
                  .cancelRemoteSetup,
              onMinimize: ref
                  .read(appControllerProvider.notifier)
                  .minimizeRemoteSetup,
            ),
        ],
      ),
    );
  }

  Widget _pageFor(AppScreen screen) => switch (screen) {
    AppScreen.servers => const ServerScreen(),
    AppScreen.threads => const ThreadListScreen(),
    AppScreen.work || AppScreen.agentWork => WorkScreen(
      onLoadRemoteImage: ref
          .read(appControllerProvider.notifier)
          .loadImagePreview,
    ),
    AppScreen.fileManager => const FileManagerScreen(),
    AppScreen.serverStatus => const ServerStatusScreen(),
    AppScreen.terminal => TerminalScreen(
      profileId: screen == AppScreen.terminal
          ? ref.read(appControllerProvider).selectedProfileId ?? ''
          : '',
    ),
  };

  int _rank(AppScreen screen) => switch (screen) {
    AppScreen.servers => 0,
    AppScreen.threads => 1,
    AppScreen.work => 2,
    AppScreen.agentWork => 3,
    AppScreen.fileManager => 2,
    AppScreen.serverStatus => 2,
    AppScreen.terminal => 2,
  };

  bool _movesForward(_AppNavigationTarget previous, _AppNavigationTarget next) {
    final sameConversationSurface =
        (previous.screen == AppScreen.work ||
            previous.screen == AppScreen.agentWork) &&
        (next.screen == AppScreen.work || next.screen == AppScreen.agentWork);
    if (sameConversationSurface && previous.threadId != next.threadId) {
      return !next.subAgentBackNavigation;
    }
    return _rank(next.screen) >= _rank(previous.screen);
  }

  void _syncMetricsPolling(AppUiState state) {
    final connectedIds =
        state.connectionStates.entries
            .where((entry) => entry.value.phase == ConnectionPhase.connected)
            .map((entry) => entry.key)
            .toList()
          ..sort();

    if (_lifecycleState != AppLifecycleState.resumed) {
      _stopForegroundMetricsPolling();
      // A Work page can have a long-running Agent turn. Metrics use a second
      // SSH exec channel and closing that channel while the Agent stream is
      // active can race inside dartssh2. Keep the last samples visible and
      // leave the connection/Agent lane exclusively to the conversation.
      if (!shouldPollBackgroundMetricsInBackground(state)) {
        _stopBackgroundMetricsPolling();
      } else {
        _syncBackgroundMetricsPolling(connectedIds);
      }
      return;
    }

    _stopBackgroundMetricsPolling();
    final visible =
        state.screen == AppScreen.servers || state.screen == AppScreen.threads;
    if (!visible) {
      _stopForegroundMetricsPolling();
      return;
    }
    final profileIds = state.screen == AppScreen.servers
        ? connectedIds
        : connectedIds.contains(state.selectedProfileId)
        ? <String>[state.selectedProfileId!]
        : const <String>[];
    final pollingKey = '${state.screen.name}:${profileIds.join(',')}';
    if (_metricsPollingKey == pollingKey) return;

    _stopForegroundMetricsPolling();
    _metricsPollingKey = pollingKey;
    if (profileIds.isEmpty) return;

    void refresh() {
      if (!mounted || _metricsPollingKey != pollingKey) return;
      final controller = ref.read(appControllerProvider.notifier);
      for (final profileId in profileIds) {
        unawaited(controller.refreshServerMetrics(profileId));
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) => refresh());
    _metricsTimer = Timer.periodic(
      _foregroundMetricsRefreshInterval,
      (_) => refresh(),
    );
  }

  void _syncBackgroundMetricsPolling(List<String> connectedIds) {
    final pollingKey = 'background:${connectedIds.join(',')}';
    if (connectedIds.isEmpty) {
      _stopBackgroundMetricsPolling();
      return;
    }
    if (_backgroundMetricsExpired &&
        _backgroundMetricsPollingKey == pollingKey) {
      return;
    }
    if (_backgroundMetricsPollingKey == pollingKey &&
        _backgroundMetricsTimer != null) {
      return;
    }

    _stopBackgroundMetricsPolling(resetExpired: false);
    _backgroundMetricsPollingKey = pollingKey;
    _backgroundMetricsExpired = false;
    final controller = ref.read(appControllerProvider.notifier);

    void refresh() {
      if (!mounted || _backgroundMetricsPollingKey != pollingKey) return;
      for (final profileId in connectedIds) {
        unawaited(controller.refreshServerMetrics(profileId));
      }
      controller.diagnosticLogger.info(
        'Metrics',
        'background_metrics_sample profiles=${connectedIds.length}',
      );
    }

    refresh();
    _backgroundMetricsTimer = Timer.periodic(
      _backgroundMetricsRefreshInterval,
      (_) => refresh(),
    );
    _backgroundMetricsExpiryTimer = Timer(_backgroundMetricsMaxDuration, () {
      if (!mounted || _backgroundMetricsPollingKey != pollingKey) return;
      _backgroundMetricsExpired = true;
      _backgroundMetricsTimer?.cancel();
      _backgroundMetricsTimer = null;
      ref
          .read(appControllerProvider.notifier)
          .diagnosticLogger
          .info('Metrics', 'background_metrics_expired duration=2h');
    });
    controller.diagnosticLogger.info(
      'Metrics',
      'background_metrics_started profiles=${connectedIds.length} duration=2h',
    );
  }

  void _stopForegroundMetricsPolling() {
    _metricsTimer?.cancel();
    _metricsTimer = null;
    _metricsPollingKey = null;
  }

  void _stopBackgroundMetricsPolling({bool resetExpired = true}) {
    if (_backgroundMetricsPollingKey != null && mounted) {
      ref
          .read(appControllerProvider.notifier)
          .diagnosticLogger
          .info('Metrics', 'background_metrics_stopped');
    }
    _backgroundMetricsTimer?.cancel();
    _backgroundMetricsExpiryTimer?.cancel();
    _backgroundMetricsTimer = null;
    _backgroundMetricsExpiryTimer = null;
    _backgroundMetricsPollingKey = null;
    if (resetExpired) _backgroundMetricsExpired = false;
  }

  void _handleTurnCompletion(TurnCompletion completion) {
    if (!mounted || _lifecycleState == AppLifecycleState.resumed) return;
    unawaited(turnCompletionNotifier.show(completion));
  }

  void _handleCompletedThreadNavigation(CompletedThreadNavigation navigation) {
    if (!mounted) return;
    unawaited(
      turnCompletionNotifier.cancel(
        navigation.profileId,
        navigation.agent,
        navigation.threadId,
      ),
    );
    unawaited(
      ref
          .read(appControllerProvider.notifier)
          .openCompletedThread(
            navigation.profileId,
            navigation.agent,
            navigation.threadId,
          ),
    );
  }

  void _syncBackgroundProtection(
    AppUiState state,
    BackgroundConnectionIntent intent,
  ) {
    if (_backgroundShutdownRequested) return;
    final required = keepsAppAliveInBackground(state) || !intent.isEmpty;
    final signature = '${required ? 1 : 0}:${intent.signature}';
    if (_backgroundProtectionSignature == signature) return;
    _backgroundProtectionSignature = signature;
    unawaited(backgroundConnectionBridge.setEnabled(required, intent: intent));
    if (required && !_notificationPermissionRequested) {
      _notificationPermissionRequested = true;
      unawaited(turnCompletionNotifier.requestPermission());
    }
  }

  void _syncSetupProxyDraft(AppUiState state) {
    final prompt = state.remoteSetup;
    final profileId = state.selectedProfileId;
    if (prompt == null || profileId == null) {
      _setupProxyKey = null;
      _setupProxyDraft = '';
      return;
    }
    final key = '$profileId:${prompt.agent.name}';
    if (_setupProxyKey == key) return;
    _setupProxyKey = key;
    _setupProxyDraft = state.profiles
        .firstWhere(
          (profile) => profile.id == profileId,
          orElse: () => const ServerProfile(),
        )
        .proxyUrl;
  }
}

class _AppNavigationTarget {
  const _AppNavigationTarget(
    this.screen,
    this.threadId,
    this.subAgentBackNavigation,
  );

  factory _AppNavigationTarget.fromState(AppUiState state) {
    final conversation =
        state.screen == AppScreen.work || state.screen == AppScreen.agentWork;
    return _AppNavigationTarget(
      state.screen,
      conversation ? state.activeThread?.id : null,
      state.subAgentBackNavigation,
    );
  }

  final AppScreen screen;
  final String? threadId;
  final bool subAgentBackNavigation;

  String get animationKey => '${screen.name}:${threadId ?? ''}';
}

bool _keepsBackgroundConnection(domain.ConnectionState state) =>
    switch (state.phase) {
      ConnectionPhase.connecting ||
      ConnectionPhase.installing ||
      ConnectionPhase.connected => true,
      ConnectionPhase.disconnected ||
      ConnectionPhase.probing ||
      ConnectionPhase.failed => false,
    };

bool keepsAppAliveInBackground(AppUiState state) =>
    state.connectionStates.values.any(_keepsBackgroundConnection) ||
    state.agentConnectionStates.values.any(_keepsBackgroundConnection) ||
    state.running;

/// Background sampling opens short-lived SSH exec channels. Keep it for the
/// server/thread surfaces, but leave the transport dedicated to a Work page's
/// long-running Agent stream.
bool shouldPollBackgroundMetricsInBackground(AppUiState state) =>
    !state.running &&
    state.screen != AppScreen.work &&
    state.screen != AppScreen.agentWork;
