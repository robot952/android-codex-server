import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app/app_controller.dart';
import '../agent/codex_protocol.dart' show codexMaxMcpToolImageBytes;
import '../agent/codex_retry_reason.dart' show isMissingPreviousResponse;
import '../agent/codex_turn_notice.dart' show isCodexFailure;
import '../domain/conversation_deep_link.dart';
import '../domain/models.dart';
import '../platform/local_file_exporter.dart';
import '../ssh/ssh_server_client.dart' show isMissingImageFile;
import 'async_question_dialog.dart';
import 'diagnostic_log_sheet.dart';
import 'markdown_links.dart';
import 'model_selection_presentation.dart';
import 'open_conversation_link.dart';
import 'reading_anchor_sliver.dart';
import 'request_usage_summary.dart';
import 'reasoning_effort_selector.dart';
import 'sub_agent_presentation.dart';
import 'theme.dart';
import 'work_content.dart';
import 'user_input_dialog.dart';

part 'command_timeline.dart';
part 'mcp_timeline.dart';
part 'persistent_mode.dart';

typedef _OpenRemoteImage =
    Future<void> Function(String path, {String? fileName});
typedef RemoteImageLoader =
    Future<Uint8List> Function(
      String path, {
      bool forceReload,
      void Function(int receivedBytes, int totalBytes)? onProgress,
    });

// Keep the Work page visually aligned with the original Compose screen
// without changing the palette used by the newer server and settings pages.
const _workSurface = Color(0xFF1F1F1F);
const _workRaised = Color(0xFF272727);
const _workBorder = Color(0xFF373737);
const _workPopupSurface = Color(0xFF303030);
const _workPopupBorder = Color(0xFF505050);
const _workPopupShape = RoundedRectangleBorder(
  borderRadius: BorderRadius.all(Radius.circular(6)),
  side: BorderSide(color: _workPopupBorder),
);
const _workGreen = Color(0xFF68C77B);
const _workLink = Color(0xFF64B5F6);
const _workAmber = Color(0xFFE5B567);
const double _turnActionIconSize = 14;
const _turnActionSize = Size.square(28);
const _turnActionStyle = ButtonStyle(
  fixedSize: WidgetStatePropertyAll(_turnActionSize),
  minimumSize: WidgetStatePropertyAll(_turnActionSize),
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  visualDensity: VisualDensity.standard,
  padding: WidgetStatePropertyAll(EdgeInsets.zero),
);
const double imageAttachmentMaxDimension = 2048;
const int imageAttachmentQuality = 82;

/// The active Codex transcript. The screen deliberately consumes domain
/// objects only; JSON-RPC parsing and connection lifetime stay in the agent
/// and controller layers.
class WorkScreen extends ConsumerStatefulWidget {
  const WorkScreen({
    super.key,
    this.onLoadRemoteImage,
    this.fileExporter = const AndroidLocalFileExporter(),
    this.imagePicker,
  });

  final RemoteImageLoader? onLoadRemoteImage;
  final LocalFileExporter fileExporter;
  final ImagePicker? imagePicker;

  @override
  ConsumerState<WorkScreen> createState() => _WorkScreenState();
}

class _WorkScreenState extends ConsumerState<WorkScreen>
    with WidgetsBindingObserver {
  final ScrollController _scrollController = ScrollController();
  final TextEditingController _composerController = TextEditingController();
  final FocusNode _composerFocus = FocusNode();
  bool _followOutput = true;
  bool _userDraggingTimeline = false;
  bool _canScrollForward = false;
  bool _refreshing = false;
  bool _preparingAttachments = false;
  bool _repairInProgress = false;
  int _attachmentSelectionGeneration = 0;
  int _copyIntent = 0;
  TimelineEntry? _editingMessage;
  final _copyMenuAnchor = GlobalKey();
  int? _pendingMarkdown;
  String? _imageLoadingPath;
  int _imageReceivedBytes = 0;
  int? _imageTotalBytes;
  String? _fileDownloadPath;
  bool _savingImage = false;
  String? _syncedThreadId;
  int? _syncedComposerClearNonce;
  int? _timelineSignature;
  List<TimelineEntry>? _displayTimelineSource;
  final _displayCache = TimelineDisplayCache();
  List<TimelineRenderRow> _displayTimelineRows = const [];
  String? _rowThreadId;
  List<Key> _rowKeys = const [];
  Map<Key, int> _sourceIndexByRowKey = const {};
  String? _latestFileChangeId;
  bool _onlyAgentActivity = false;
  Map<int, String> _turnEnds = const {};
  double _lastBottomInset = 0;
  String? _viewportThreadId;
  bool _initialBottomPending = true;
  bool _bottomAnchorScheduled = false;
  final GlobalKey _paginationViewportKey = GlobalKey();
  final GlobalKey _transcriptItemsSliverKey = GlobalKey();
  double _transcriptBottomGap = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!shouldDismissWorkKeyboard(state)) return;
    FocusManager.instance.primaryFocus?.unfocus();
    unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scrollController.dispose();
    _composerController.dispose();
    _composerFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(appControllerProvider);
    final controller = ref.read(appControllerProvider.notifier);
    ref.listen<(String?, AgentKind, String?, AppScreen)>(
      appControllerProvider.select(
        (value) => (
          value.selectedProfileId,
          value.activeAgent,
          value.activeThread?.id,
          value.screen,
        ),
      ),
      (previous, current) {
        if (previous != current) {
          _attachmentSelectionGeneration += 1;
          _copyIntent += 1;
          _pendingMarkdown = null;
          _editingMessage = null;
        }
      },
    );
    final isAgentWork = state.screen == AppScreen.agentWork;
    final readOnly = state.isThreadReadOnly;
    ref.listen<bool>(
      appControllerProvider.select((value) => value.isThreadReadOnly),
      (previous, current) {
        if (!current || previous == true) return;
        _composerFocus.unfocus();
        unawaited(
          SystemChannels.textInput.invokeMethod<void>('TextInput.hide'),
        );
      },
    );
    final back = isAgentWork
        ? controller.backFromSubAgentThread
        : controller.backToThreadList;
    final backTooltip = state.screen == AppScreen.agentWork
        ? '返回上级会话'
        : '返回会话列表';
    if (_editingMessage != null &&
        (readOnly ||
            (_displayTimelineSource != state.timeline &&
                !state.timeline.contains(_editingMessage)))) {
      _editingMessage = null;
    }
    _syncDraft(state);
    _syncDisplayTimeline(state.timeline, state.activeThread?.id);
    _syncViewport(state, MediaQuery.viewInsetsOf(context).bottom);
    final thread = state.activeThread;
    if (thread == null) {
      return Scaffold(
        appBar: AppBar(
          leading: IconButton(
            tooltip: backTooltip,
            onPressed: back,
            icon: const Icon(Icons.arrow_back),
          ),
          title: const Text('会话'),
        ),
        body: const Center(child: Text('正在读取会话…')),
      );
    }

    final showRepair =
        state.screen == AppScreen.work &&
        state.activeAgent == AgentKind.codex &&
        !readOnly;
    final canRepair =
        showRepair &&
        _editingMessage == null &&
        !_preparingAttachments &&
        controller.canRepairActiveThread;
    final page = Scaffold(
      resizeToAvoidBottomInset: false,
      appBar: AppBar(
        toolbarHeight: 64,
        leading: IconButton(
          tooltip: backTooltip,
          onPressed: back,
          icon: const Icon(Icons.arrow_back),
        ),
        titleSpacing: 0,
        title: isAgentWork
            ? _SubAgentPageTitle(
                threadId: thread.id,
                name: state.activeAgentName ?? '',
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    thread.title.isNotEmpty
                        ? thread.title
                        : state.activeAgentName?.isNotEmpty == true
                        ? state.activeAgentName!
                        : '未命名任务',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (thread.cwd.isNotEmpty)
                    Text(
                      thread.cwd,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                ],
              ),
        actions: [
          if (_fileDownloadPath != null || _pendingMarkdown != null)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12),
              child: Center(
                child: SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
            ),
          if (!readOnly || state.selectedProfileId != null)
            PopupMenuButton<String>(
              key: Key(
                readOnly ? 'work-readonly-copy-menu' : 'work-action-menu',
              ),
              icon: Icon(Icons.more_vert, key: _copyMenuAnchor),
              tooltip: readOnly ? '复制会话' : '会话操作',
              enabled: !state.loading && !state.attachmentUploading,
              color: _workPopupSurface,
              surfaceTintColor: Colors.transparent,
              shadowColor: Colors.black87,
              elevation: 12,
              constraints: const BoxConstraints(minWidth: 112, maxWidth: 232),
              menuPadding: const EdgeInsets.symmetric(vertical: 8),
              position: PopupMenuPosition.under,
              offset: const Offset(0, 8),
              popUpAnimationStyle: AnimationStyle.noAnimation,
              shape: _workPopupShape,
              onSelected: (value) =>
                  unawaited(_handleWorkAction(value, state, controller)),
              itemBuilder: (context) => [
                if (!readOnly && state.activeAgentCapabilities.renameThread)
                  PopupMenuItem(
                    value: 'rename',
                    enabled: !state.submitting,
                    height: 48,
                    padding: EdgeInsets.zero,
                    child: const _WorkPopupMenuRow(
                      icon: Icons.edit,
                      label: '重命名',
                    ),
                  ),
                if (state.selectedProfileId != null)
                  PopupMenuItem(
                    value: 'copy',
                    height: 48,
                    padding: EdgeInsets.zero,
                    child: _WorkPopupMenuRow(
                      icon: Icons.copy_outlined,
                      label: '复制',
                      submenu: true,
                      allowReadOnly: readOnly,
                    ),
                  ),
                if (showRepair)
                  PopupMenuItem(
                    value: 'repair',
                    enabled: canRepair,
                    height: 48,
                    padding: EdgeInsets.zero,
                    child: Opacity(
                      opacity: canRepair ? 1 : 0.45,
                      child: const _WorkPopupMenuRow(
                        icon: Icons.healing_outlined,
                        label: '修复对话',
                      ),
                    ),
                  ),
                if (!readOnly &&
                    state.activeAgentCapabilities.archiveThread &&
                    state.screen != AppScreen.agentWork)
                  PopupMenuItem(
                    value: 'archive',
                    enabled: !state.submitting && !state.running,
                    height: 48,
                    padding: EdgeInsets.zero,
                    child: const _WorkPopupMenuRow(
                      icon: Icons.archive,
                      label: '归档',
                    ),
                  ),
                if (!readOnly && state.activeAgentCapabilities.threadGoals)
                  PopupMenuItem(
                    value: 'goal',
                    enabled: !state.submitting,
                    height: 48,
                    padding: EdgeInsets.zero,
                    child: _WorkPopupMenuRow(
                      icon: Icons.track_changes,
                      label: state.activeGoal == null ? '设置目标' : '编辑目标',
                    ),
                  ),
                if (!readOnly && state.debugModeEnabled)
                  const PopupMenuDivider(height: 1),
                if (!readOnly && state.debugModeEnabled)
                  const PopupMenuItem(
                    value: 'debug-logs',
                    height: 48,
                    padding: EdgeInsets.zero,
                    child: _WorkPopupMenuRow(
                      icon: Icons.bug_report,
                      label: '添加崩溃 / Debug 日志',
                    ),
                  ),
              ],
            ),
        ],
      ),
      body: Stack(
        children: [
          Column(
            children: [
              Expanded(
                child: _Transcript(
                  state: state,
                  rows: _displayTimelineRows,
                  rowKeys: _rowKeys,
                  sourceIndexByRowKey: _sourceIndexByRowKey,
                  latestFileChangeId: _latestFileChangeId,
                  turnEnds: _turnEnds,
                  showTurnActions:
                      state.activeAgent == AgentKind.codex &&
                          state.screen == AppScreen.work
                      ? controller.isCompletedTurn
                      : null,
                  showFork: controller.supportsActiveThreadFork,
                  editing: _editingMessage != null,
                  buildUserMessage: (entry, leadingActions) {
                    if (entry == _editingMessage) {
                      return _HistoryMessageEditor(
                        entry: entry,
                        canSend: controller.canEditUserMessage(entry),
                        onCancel: () => setState(() => _editingMessage = null),
                        onSend: (text) =>
                            _sendEdit(state, controller, entry, text),
                        attachments: _messageAttachments(entry),
                      );
                    }
                    return _UserMessageTimelineCard(
                      entry: entry,
                      leadingActions: leadingActions,
                      attachments: _messageAttachments(entry),
                      onTextSelectionChanged: _pauseFollowOutputForSelection,
                      onCopy:
                          entry.text.trim().isNotEmpty &&
                              entry.detailsItemId.isEmpty
                          ? () => _copyUserMessage(entry)
                          : null,
                      onEdit:
                          _editingMessage == null &&
                              !_preparingAttachments &&
                              controller.canEditUserMessage(entry)
                          ? () {
                              _composerFocus.unfocus();
                              setState(() => _editingMessage = entry);
                            }
                          : null,
                    );
                  },
                  canCopyAtTurn: (turnId) =>
                      controller.finalReplyForTurn(turnId) != null,
                  onCopyAtTurn: (turnId) => _copyTurnReply(controller, turnId),
                  canForkAtTurn: controller.canForkAtTurn,
                  onForkAtTurn: (turnId) => _confirmFork(controller, turnId),
                  onRepair: canRepair
                      ? () => _confirmRepair(state, controller)
                      : null,
                  controller: _scrollController,
                  onOpenImage: (path, {fileName}) =>
                      _openRemoteImage(path, fileName: fileName),
                  imageLoadingPath: _imageLoadingPath,
                  onOpenRemoteFile: _downloadRemoteFile,
                  onOpenDiff: _openDiff,
                  onSaveImage: _saveImage,
                  onOpenSubAgent: controller.openSubAgentThread,
                  onRefresh:
                      state.olderTurnsCursor == null ||
                          state.loading ||
                          state.olderTurnsLoading ||
                          _refreshing
                      ? null
                      : () => _loadOlder(controller, state),
                  onScrollNotification: _onTranscriptScroll,
                  onTextSelectionChanged: _pauseFollowOutputForSelection,
                  initialBottomPending: _initialBottomPending,
                  paginationViewportKey: _paginationViewportKey,
                  transcriptItemsSliverKey: _transcriptItemsSliverKey,
                  bottomGap: _transcriptBottomGap,
                  onRefreshStart: _preparePagination,
                  showJumpToBottom:
                      _editingMessage == null &&
                      state.timeline.isNotEmpty &&
                      !_followOutput &&
                      _canScrollForward,
                  onJumpToBottom: _jumpToBottom,
                  onReview: controller.reviewChanges,
                  onRollback: () => _confirmRollback(controller),
                ),
              ),
              if (state.approval case final prompt?
                  when !readOnly && prompt.kind != ApprovalKind.userInput)
                _ApprovalPanel(
                  key: ValueKey(prompt.requestId),
                  prompt: prompt,
                  submitting: state.submitting,
                  onAnswer: controller.answerApproval,
                ),
              if (!isAgentWork && thread.isExternallyOwned)
                _ExternallyOwnedThreadBanner(
                  loading: state.loading,
                  onRetry: controller.retryActiveThread,
                  allowTakeover: state.activeAgent == AgentKind.codex,
                  onTakeover: () => _confirmForceTakeover(controller),
                ),
              if (_editingMessage != null)
                SizedBox(height: MediaQuery.viewInsetsOf(context).bottom)
              else if (!readOnly)
                _Composer(
                  state: state,
                  controller: _composerController,
                  focusNode: _composerFocus,
                  attachmentBusy: _preparingAttachments,
                  onChanged: controller.setComposerDraft,
                  onTakePhoto: _takePhoto,
                  onAttachImage: () => _pickAttachments(imagesOnly: true),
                  onAttachFile: () => _pickAttachments(imagesOnly: false),
                  onRemoveAttachment: controller.removeAttachment,
                  onSend: () => controller.sendMessage(),
                  onStop: () => _confirmStop(controller),
                  onModelTap: () => unawaited(_showModelSheet(context, state)),
                  onPermissionTap: () =>
                      _showPermissionSheet(context, state, controller),
                  onAction: (value) =>
                      _handleComposerAction(value, state, controller),
                  onEditGoal: () => _showGoalDialog(state, controller),
                  onToggleGoal: () => _toggleGoal(state, controller),
                  onClearGoal: () => _confirmClearGoal(controller),
                  onDeleteQueued: controller.deleteQueuedMessage,
                  onEditQueued: (message) =>
                      _editQueuedMessage(message, controller),
                  onSteerQueued: controller.steerQueuedMessage,
                ),
            ],
          ),
          if (_imageLoadingPath case final path?)
            _RemoteImageLoadingOverlay(
              path: path,
              receivedBytes: _imageReceivedBytes,
              totalBytes: _imageTotalBytes,
            ),
        ],
      ),
    );
    return isAgentWork
        ? page
        : UserInputPromptHost(child: AsyncQuestionPromptHost(child: page));
  }

  Future<void> _handleWorkAction(
    String action,
    AppUiState state,
    AppController controller,
  ) async {
    if (action == 'copy') {
      await _showConversationCopyMenu(state, controller);
      return;
    }
    if (ref.read(appControllerProvider).isThreadReadOnly) return;
    switch (action) {
      case 'rename':
        await _showRenameDialog(state, controller);
      case 'repair':
        await _confirmRepair(state, controller);
      case 'archive':
        await _confirmArchive(state, controller);
      case 'goal':
        await _showGoalDialog(state, controller);
      case 'debug-logs':
        await _addDebugLogs(controller);
    }
  }

  bool _onConversation(AppUiState source) {
    if (!mounted) return false;
    final current = ref.read(appControllerProvider);
    return (current.screen == AppScreen.work ||
            current.screen == AppScreen.agentWork) &&
        current.screen == source.screen &&
        current.selectedProfileId == source.selectedProfileId &&
        current.activeAgent == source.activeAgent &&
        current.activeThread?.id == source.activeThread?.id;
  }

  Future<void> _showConversationCopyMenu(
    AppUiState source,
    AppController controller,
  ) async {
    final profileId = source.selectedProfileId;
    final threadId = source.activeThread?.id;
    if (profileId == null || threadId == null || !_onConversation(source)) {
      return;
    }
    final menuIntent = _copyIntent;
    final anchor = _copyMenuAnchor.currentContext?.findRenderObject();
    final overlay = Navigator.of(context).overlay?.context.findRenderObject();
    if (anchor is! RenderBox || overlay is! RenderBox) return;
    final topRight = anchor.localToGlobal(
      Offset(anchor.size.width, anchor.size.height + 8),
      ancestor: overlay,
    );
    final choice = await showMenu<String>(
      context: context,
      semanticLabel: '复制会话',
      position: RelativeRect.fromSize(topRight & Size.zero, overlay.size),
      color: _workPopupSurface,
      shape: _workPopupShape,
      elevation: 12,
      shadowColor: Colors.black87,
      surfaceTintColor: Colors.transparent,
      popUpAnimationStyle: AnimationStyle.noAnimation,
      items: [
        const PopupMenuItem(
          value: 'link',
          padding: EdgeInsets.zero,
          child: _WorkPopupMenuRow(
            icon: Icons.link,
            label: '复制深度链接',
            allowReadOnly: true,
          ),
        ),
        PopupMenuItem(
          value: 'markdown',
          enabled: _pendingMarkdown == null,
          padding: EdgeInsets.zero,
          child: const _WorkPopupMenuRow(
            icon: Icons.description_outlined,
            label: '复制为 Markdown',
            allowReadOnly: true,
          ),
        ),
      ],
    );
    if (choice == null ||
        !_onConversation(source) ||
        menuIntent != _copyIntent) {
      return;
    }
    final markdown = choice == 'markdown';
    if (markdown && _pendingMarkdown != null) return;
    final intent = ++_copyIntent;
    bool stillCurrent() => intent == _copyIntent && _onConversation(source);
    if (markdown) setState(() => _pendingMarkdown = intent);
    try {
      final text = markdown
          ? await controller.exportActiveThreadMarkdown()
          : ConversationDeepLink(
              profileId: profileId,
              agent: source.activeAgent,
              threadId: threadId,
            ).toUri().toString();
      if (!mounted || !stillCurrent()) return;
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted && stillCurrent()) {
        _showNotice(context, markdown ? '已复制对话 Markdown' : '已复制深度链接');
      }
    } catch (error) {
      if (mounted && stillCurrent()) {
        _showNotice(
          context,
          error is StateError || (!markdown && error is FormatException)
              ? _displayError(error, '复制失败，请重试')
              : '复制失败，请重试',
        );
      }
    } finally {
      if (mounted && _pendingMarkdown == intent) {
        setState(() => _pendingMarkdown = null);
      }
    }
  }

  Future<void> _addDebugLogs(AppController controller) async {
    final selectionGeneration = _attachmentSelectionGeneration;
    try {
      final availableSlots =
          maxPendingAttachmentCount -
          ref.read(appControllerProvider).attachments.length;
      if (availableSlots <= 0) {
        _showNotice(context, '输入框最多保留 $maxPendingAttachmentCount 个附件');
        return;
      }
      final ids = await pickDiagnosticLogIds(
        context,
        logger: controller.diagnosticLogger,
        title: '添加崩溃 / Debug 日志',
        maxSelection: availableSlots,
      );
      if (ids == null ||
          ids.isEmpty ||
          !_canApplyAttachmentSelection(selectionGeneration)) {
        return;
      }
      final before = ref.read(appControllerProvider).attachments.length;
      await controller.addDebugLogAttachments(ids);
      if (!mounted) return;
      final after = ref.read(appControllerProvider).attachments.length;
      if (after > before) {
        _showNotice(context, '日志已添加到输入框，请点击发送');
      }
    } catch (error) {
      if (mounted) _showNotice(context, _displayError(error, '添加 Debug 日志失败'));
    }
  }

  bool _canApplyAttachmentSelection(int generation) =>
      mounted &&
      generation == _attachmentSelectionGeneration &&
      !ref.read(appControllerProvider).isThreadReadOnly;

  Future<void> _editQueuedMessage(
    QueuedMessage message,
    AppController controller,
  ) async {
    if (!controller.beginEditQueuedMessage(message.id)) return;
    try {
      await showDialog<void>(
        context: context,
        builder: (context) => _ThreadMutationRouteGuard(
          child: _QueuedMessageEditor(
            message: message,
            imagePicker: widget.imagePicker,
            prepareAttachments: (uploads, existing) =>
                controller.prepareLocalAttachments(uploads, existing: existing),
            onSave: (text, attachments) => controller.updateQueuedMessage(
              message.id,
              text: text,
              attachments: attachments,
            ),
          ),
        ),
      );
    } finally {
      controller.cancelEditQueuedMessage(message.id);
    }
  }

  Future<void> _handleComposerAction(
    String action,
    AppUiState state,
    AppController controller,
  ) async {
    if (ref.read(appControllerProvider).isThreadReadOnly) return;
    switch (action) {
      case 'goal':
        await _showGoalDialog(state, controller);
      case 'toggle-goal':
        await _toggleGoal(state, controller);
      case 'clear-goal':
        await _confirmClearGoal(controller);
      case 'compact':
        final confirmed = await _confirm(
          title: '压缩会话',
          message: '是否压缩当前会话？压缩后可以释放一部分上下文空间。',
          confirmLabel: '压缩',
        );
        if (confirmed) await controller.compactActiveThread();
      case 'model':
        await _showModelSheet(context, state);
      case 'permissions':
        await _showPermissionSheet(context, state, controller);
    }
  }

  Future<void> _showRenameDialog(
    AppUiState state,
    AppController controller,
  ) async {
    final text = TextEditingController(text: state.activeThread?.title ?? '');
    final name = await showDialog<String>(
      context: context,
      builder: (context) => _ThreadMutationRouteGuard(
        child: AlertDialog(
          title: const Text('重命名任务'),
          content: TextField(
            controller: text,
            autofocus: true,
            maxLines: 1,
            textInputAction: TextInputAction.done,
            onSubmitted: (value) => Navigator.of(context).pop(value),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(text.text),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    text.dispose();
    if (name != null) await controller.renameActiveThread(name);
  }

  Future<void> _confirmRepair(
    AppUiState source,
    AppController controller,
  ) async {
    bool available() =>
        _onConversation(source) &&
        _editingMessage == null &&
        !_preparingAttachments &&
        controller.canRepairActiveThread;
    if (_repairInProgress || !available()) return;
    _repairInProgress = true;
    try {
      final action = await showDialog<_RepairAction>(
        context: context,
        builder: (_) =>
            const _ThreadMutationRouteGuard(child: _RepairOptionsDialog()),
      );
      if (action == null || !available()) return;
      if (action == _RepairAction.newThread) {
        final confirmed = await _confirm(
          title: '新建对话恢复？',
          message:
              '在同一工作目录新建对话，用最近的可读消息作为背景（最多 120 条，共 6 万字符以内）。'
              '不带入旧的上游状态和附件。\n\n'
              '原对话和文件保持不变。查看旧消息时，请打开原对话。\n\n'
              '如果上一轮失败，提问会预填到输入框，不会自动发送。发送第一条新消息后，新对话才会保存到列表。',
          confirmLabel: '确认修复',
          scrollable: true,
        );
        if (confirmed && available()) await controller.repairActiveThread();
        return;
      }
      final reconnect = action == _RepairAction.reconnect;
      final restore = action == _RepairAction.restore;
      if (!reconnect) {
        final confirmed = await _confirm(
          title: restore ? '恢复上次备份？' : '原地修复对话？',
          message: restore
              ? '将当前会话还原到上次原地修复前的状态，旧的上游错误也可能再次出现。'
                    '仅在修复后没有新增历史时可以恢复。\n\n不会自动重发消息。'
              : '先在服务器上备份原记录，再解除最近一次文字压缩与旧响应 ID 的关联，'
                    '让 Codex 重新读取已有摘要。保留原会话 ID、消息和附件记录，不会自动重发消息。\n\n'
                    '仅支持部分 Linux 服务器和压缩格式。无法保证上游恢复。'
                    '发送新消息等操作会新增历史，之后将不能直接恢复备份。',
          confirmLabel: restore ? '确认恢复' : '确认原地修复',
          destructive: true,
          scrollable: true,
        );
        if (!confirmed || !available()) return;
      }
      final blocked = reconnect
          ? controller.originalRepairBlockReason
          : controller.historyRepairBlockReason;
      if (blocked != null) {
        if (mounted) _showNotice(context, blocked);
        return;
      }
      final notice = reconnect
          ? await controller.reconnectActiveThread()
          : await controller.rebuildActiveThread(restore: restore);
      if (notice != null && mounted && _onConversation(source)) {
        _showNotice(context, notice);
      }
    } finally {
      _repairInProgress = false;
    }
  }

  Future<void> _confirmArchive(
    AppUiState state,
    AppController controller,
  ) async {
    final confirmed = await _confirm(
      title: '归档任务',
      message: state.activeThread?.title ?? '',
      confirmLabel: '归档',
    );
    if (confirmed) await controller.archiveActiveThread();
  }

  Future<void> _confirmRollback(AppController controller) async {
    final confirmed = await _confirm(
      title: '撤销上一轮',
      message: '这只会回退 Agent 会话历史，不会自动恢复服务器上的本地文件。需要恢复文件时，请使用版本控制或手动编辑。',
      confirmLabel: '继续撤销',
    );
    if (confirmed) await controller.rollbackActiveThread();
  }

  Widget? _messageAttachments(TimelineEntry entry) {
    if (entry.attachments.isEmpty) return null;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        for (final attachment in entry.attachments)
          _AttachmentChip(
            attachment: attachment,
            loading: _imageLoadingPath == attachment.remotePath,
            onOpenImage: _openRemoteImage,
          ),
      ],
    );
  }

  Future<void> _copyUserMessage(TimelineEntry entry) async {
    final intent = ++_copyIntent;
    try {
      await Clipboard.setData(ClipboardData(text: entry.text));
      if (mounted && intent == _copyIntent) _showNotice(context, '已复制消息');
    } catch (_) {
      if (mounted && intent == _copyIntent) _showNotice(context, '复制消息失败，请重试');
    }
  }

  Future<bool> _sendEdit(
    AppUiState source,
    AppController controller,
    TimelineEntry entry,
    String text,
  ) async {
    if (!_onConversation(source) || entry != _editingMessage) return false;
    final accepted = await controller.editUserMessage(entry, text);
    if (accepted && _onConversation(source)) {
      setState(() => _editingMessage = null);
      _jumpToBottom();
    }
    return accepted;
  }

  Future<void> _copyTurnReply(AppController controller, String turnId) async {
    final source = ref.read(appControllerProvider);
    final reply = controller.finalReplyForTurn(turnId);
    if (reply == null) return;
    final intent = ++_copyIntent;
    bool onSource() {
      if (!mounted || intent != _copyIntent) return false;
      final current = ref.read(appControllerProvider);
      return current.screen == AppScreen.work &&
          current.selectedProfileId == source.selectedProfileId &&
          current.activeAgent == source.activeAgent &&
          current.activeThread?.id == source.activeThread?.id;
    }

    try {
      final text = await controller.textForCopyAtTurn(turnId);
      if (!mounted || !onSource()) return;
      // A refreshed history can hide or replace the selected item while its
      // full text is loading, even without leaving the conversation.
      if (controller.finalReplyForTurn(turnId)?.id != reply.id) return;
      if (text == null || text.isEmpty) {
        _showNotice(context, '未取得本轮完整回复，未复制');
        return;
      }
      // Keep Markdown, indentation and leading/trailing whitespace intact.
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted && onSource()) _showNotice(context, '已复制本轮回复');
    } catch (_) {
      if (mounted && onSource()) _showNotice(context, '复制本轮回复失败，请重试');
    }
  }

  Future<void> _confirmFork(AppController controller, String turnId) async {
    if (!controller.canForkAtTurn(turnId)) return;
    final source = ref.read(appControllerProvider);
    final confirmed = await _confirm(
      title: '从此处分叉？',
      message: '新对话会保留到本轮结束的历史。原对话不变，工作目录和文件仍然共用。',
      confirmLabel: '创建分支',
    );
    if (!mounted || !confirmed) return;
    final current = ref.read(appControllerProvider);
    if (current.selectedProfileId != source.selectedProfileId ||
        current.activeAgent != source.activeAgent ||
        current.activeThread?.id != source.activeThread?.id ||
        !controller.canForkAtTurn(turnId)) {
      return;
    }
    await controller.forkAtTurn(turnId);
  }

  Future<void> _confirmStop(AppController controller) async {
    final state = ref.read(appControllerProvider);
    final preparingSend =
        !state.running && (state.attachmentUploading || state.submitting);
    final confirmed = await _confirm(
      title: preparingSend ? '停止发送' : '停止当前回复',
      message: preparingSend
          ? '确定停止本次发送吗？待发送消息会保留，消息队列会暂停。'
          : '确定停止当前正在运行的回复吗？已经生成的内容会保留，消息队列会暂停。',
      confirmLabel: '停止',
      destructive: true,
      icon: Icons.stop_circle_outlined,
    );
    if (confirmed) await controller.stopMessage();
  }

  Future<void> _showGoalDialog(
    AppUiState state,
    AppController controller,
  ) async {
    final text = TextEditingController(text: state.activeGoal?.objective ?? '');
    var canSave = text.text.trim().isNotEmpty;
    final objective = await showDialog<String>(
      context: context,
      builder: (context) => _ThreadMutationRouteGuard(
        child: StatefulBuilder(
          builder: (context, setDialogState) => AlertDialog(
            icon: const Icon(Icons.track_changes_outlined),
            title: Text(state.activeGoal == null ? '设置目标' : '编辑目标'),
            content: TextField(
              controller: text,
              autofocus: true,
              minLines: 3,
              maxLines: 6,
              maxLength: 4000,
              onChanged: (value) =>
                  setDialogState(() => canSave = value.trim().isNotEmpty),
              decoration: const InputDecoration(
                labelText: '目标',
                hintText: '设置要持续追逐的目标',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: canSave
                    ? () => Navigator.of(context).pop(text.text)
                    : null,
                child: const Text('保存'),
              ),
            ],
          ),
        ),
      ),
    );
    text.dispose();
    if (objective != null) await controller.setActiveGoal(objective);
  }

  Future<void> _toggleGoal(AppUiState state, AppController controller) async {
    if (state.activeGoal?.status == ThreadGoalStatus.active) {
      final confirmed = await _confirm(
        title: '暂停目标',
        message: '确定暂停当前目标吗？之后可以随时继续。',
        confirmLabel: '暂停',
        icon: Icons.pause_circle_outline,
      );
      if (!confirmed) return;
    }
    await controller.toggleActiveGoalPause();
  }

  Future<void> _confirmClearGoal(AppController controller) async {
    final confirmed = await _confirm(
      title: '删除目标',
      message: '删除当前会话的目标？',
      confirmLabel: '删除',
      destructive: true,
      icon: Icons.delete_outline,
    );
    if (confirmed) await controller.clearActiveGoal();
  }

  Future<void> _showPermissionSheet(
    BuildContext context,
    AppUiState state,
    AppController controller,
  ) async {
    final isClaude = state.activeAgent == AgentKind.claudeCode;
    final selectedMode =
        isClaude && state.approvalMode != ApprovalMode.fullAccess
        ? ApprovalMode.requestApproval
        : state.approvalMode;
    final selected = await showModalBottomSheet<ApprovalMode>(
      context: context,
      showDragHandle: true,
      builder: (context) => _ThreadMutationRouteGuard(
        child: SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.only(bottom: 12),
            children: [
              const ListTile(
                leading: Icon(Icons.shield_outlined),
                title: Text('权限'),
              ),
              for (final mode in ApprovalMode.values.where(
                (mode) => !isClaude || mode != ApprovalMode.autoApprove,
              ))
                ListTile(
                  leading: Icon(_approvalModeIcon(mode)),
                  title: Text(mode.label),
                  subtitle: Text(
                    isClaude
                        ? mode == ApprovalMode.fullAccess
                              ? '自动批准 Claude Code 发来的工具权限请求，提问仍需回答'
                              : '沿用服务器 Claude Code 权限规则，需要授权时在此确认'
                        : mode.description,
                  ),
                  trailing: mode == selectedMode
                      ? const Icon(Icons.check_circle, color: codexAmber)
                      : null,
                  onTap: () => Navigator.of(context).pop(mode),
                ),
            ],
          ),
        ),
      ),
    );
    if (selected == null || selected == state.approvalMode || !mounted) return;
    if (selected == ApprovalMode.fullAccess) {
      final confirmed = await _confirm(
        title: '启用完全访问',
        message: isClaude
            ? '将自动批准 Claude Code 的工具权限请求，可能修改服务器文件或执行命令。'
            : '${state.activeAgent.label} 将不受工作区沙箱限制。',
        confirmLabel: '启用',
        destructive: true,
      );
      if (!confirmed) return;
    }
    await controller.selectApprovalMode(selected);
  }

  Future<bool> _confirm({
    required String title,
    required String message,
    required String confirmLabel,
    bool destructive = false,
    bool scrollable = false,
    IconData? icon,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => _ThreadMutationRouteGuard(
        child: AlertDialog(
          scrollable: scrollable,
          icon: icon == null ? null : Icon(icon),
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(
                confirmLabel,
                style: destructive
                    ? TextStyle(color: Theme.of(context).colorScheme.error)
                    : null,
              ),
            ),
          ],
        ),
      ),
    );
    return result == true;
  }

  Future<void> _confirmForceTakeover(AppController controller) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: const Icon(Icons.power_settings_new),
        title: const Text('强制接管会话？'),
        content: const Text(
          '这会终止当前 SSH 用户下的全部 Codex app-server 回合，可能中断其他会话。'
          '不会终止 OpenCode 或 SSH。确定后将重新连接并尝试接管当前对话。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(
              '终止并接管',
              style: TextStyle(
                color: Theme.of(dialogContext).colorScheme.error,
              ),
            ),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await controller.forceTakeoverActiveThread();
    }
  }

  Future<void> _pickAttachments({required bool imagesOnly}) async {
    if (_preparingAttachments ||
        ref.read(appControllerProvider).isThreadReadOnly) {
      return;
    }
    if (imagesOnly) {
      await _pickImageAttachments();
      return;
    }
    final selectionGeneration = _attachmentSelectionGeneration;
    try {
      setState(() => _preparingAttachments = true);
      final result = await FilePicker.pickFiles(
        dialogTitle: '选择文件',
        type: FileType.any,
        allowMultiple: true,
        withReadStream: true,
        readSequential: true,
      );
      if (result == null ||
          result.files.isEmpty ||
          !_canApplyAttachmentSelection(selectionGeneration)) {
        return;
      }
      if (!mounted || !context.mounted) return;
      final state = ref.read(appControllerProvider);
      if (state.attachments.length + result.files.length >
          maxPendingAttachmentCount) {
        _showNotice(context, '每次最多保留 $maxPendingAttachmentCount 个待发送附件');
        return;
      }
      final uploads = <LocalAttachmentUpload>[];
      Object? firstError;
      var selectedBytes = 0;
      for (final file in result.files) {
        try {
          final mimeType = attachmentMimeType(file.name);
          final text = isTextAttachment(file.name, mimeType);
          final limit = text
              ? maxInlineTextAttachmentBytes
              : maxLocalAttachmentBytes;
          final bytes = await _readPickedFile(file, maxBytes: limit);
          selectedBytes += bytes.length;
          if (selectedBytes > maxPendingAttachmentTotalBytes) {
            throw StateError('一次选择的附件总大小不能超过 40 MB');
          }
          uploads.add(
            LocalAttachmentUpload(
              name: file.name,
              bytes: bytes,
              mimeType: mimeType,
              textContent: text
                  ? utf8.decode(bytes, allowMalformed: true)
                  : null,
            ),
          );
        } catch (error) {
          firstError ??= error;
        }
      }
      if (uploads.isNotEmpty &&
          _canApplyAttachmentSelection(selectionGeneration)) {
        await ref
            .read(appControllerProvider.notifier)
            .uploadAttachments(uploads);
      }
      if (firstError != null && mounted) {
        _showNotice(context, _displayError(firstError, '读取附件失败'));
      }
    } catch (error) {
      if (mounted) {
        _showNotice(context, _displayError(error, '选择附件失败'));
      }
    } finally {
      if (mounted) setState(() => _preparingAttachments = false);
    }
  }

  Future<void> _pickImageAttachments() async {
    final selectionGeneration = _attachmentSelectionGeneration;
    final state = ref.read(appControllerProvider);
    final availableSlots = maxPendingAttachmentCount - state.attachments.length;
    if (availableSlots <= 0) {
      _showNotice(context, '输入框最多保留 $maxPendingAttachmentCount 个附件');
      return;
    }
    try {
      setState(() => _preparingAttachments = true);
      final images = await pickCompressedGalleryImages(
        widget.imagePicker ?? ImagePicker(),
        limit: availableSlots,
      );
      if (images.isEmpty ||
          !_canApplyAttachmentSelection(selectionGeneration)) {
        return;
      }
      if (images.length > availableSlots) {
        throw StateError('每次最多保留 $maxPendingAttachmentCount 个待发送附件');
      }
      final uploads = <LocalAttachmentUpload>[];
      var selectedBytes = 0;
      for (final image in images) {
        final upload = await imagePickerAttachment(image);
        selectedBytes += upload.bytes.length;
        if (selectedBytes > maxPendingAttachmentTotalBytes) {
          throw StateError('压缩后的图片总大小不能超过 40 MB');
        }
        uploads.add(upload);
      }
      if (uploads.isNotEmpty &&
          _canApplyAttachmentSelection(selectionGeneration)) {
        await ref
            .read(appControllerProvider.notifier)
            .uploadAttachments(uploads);
      }
    } catch (error) {
      if (mounted) {
        _showNotice(context, _displayError(error, '选择图片失败'));
      }
    } finally {
      if (mounted) setState(() => _preparingAttachments = false);
    }
  }

  Future<void> _takePhoto() async {
    final selectionGeneration = _attachmentSelectionGeneration;
    if (_preparingAttachments ||
        ref.read(appControllerProvider).isThreadReadOnly) {
      return;
    }
    if (ref.read(appControllerProvider).attachments.length >=
        maxPendingAttachmentCount) {
      _showNotice(context, '输入框最多保留 $maxPendingAttachmentCount 个附件');
      return;
    }
    try {
      setState(() => _preparingAttachments = true);
      final photo = await takeCompressedPhoto(
        widget.imagePicker ?? ImagePicker(),
      );
      if (photo == null || !_canApplyAttachmentSelection(selectionGeneration)) {
        return;
      }
      final upload = await imagePickerAttachment(photo);
      if (!_canApplyAttachmentSelection(selectionGeneration)) return;
      await ref.read(appControllerProvider.notifier).uploadAttachments(
        <LocalAttachmentUpload>[upload],
      );
    } catch (error) {
      if (mounted) _showNotice(context, _displayError(error, '拍照失败'));
    } finally {
      if (mounted) setState(() => _preparingAttachments = false);
    }
  }

  Future<void> _downloadRemoteFile(String path) async {
    if (_fileDownloadPath != null) {
      _showNotice(context, '已有文件正在下载');
      return;
    }
    final fileName = remoteDownloadFileName(path);
    LocalFileExportSession? export;
    var completed = false;
    try {
      export = await widget.fileExporter.begin(
        fileName: fileName,
        mimeType: attachmentMimeType(fileName),
      );
      if (export == null || !mounted) return;
      setState(() => _fileDownloadPath = path);
      await ref
          .read(appControllerProvider.notifier)
          .downloadRemoteFile(path, writeChunk: export.write);
      await export.complete();
      completed = true;
      if (mounted) _showNotice(context, '已保存 $fileName');
    } catch (error) {
      if (mounted) {
        _showNotice(context, _displayError(error, '保存远程文件失败'));
      }
    } finally {
      if (!completed && export != null) {
        try {
          await export.abort();
        } catch (_) {}
      }
      if (mounted) setState(() => _fileDownloadPath = null);
    }
  }

  Future<void> _openRemoteImage(
    String path, {
    String? fileName,
    bool forceReload = false,
  }) async {
    final normalized = path.trim();
    if (normalized.isEmpty || _imageLoadingPath != null) return;
    final loader = widget.onLoadRemoteImage;
    if (loader == null) {
      _showNotice(context, '图片预览需要已连接的 SSH 文件通道');
      return;
    }
    final imageScope = _attachmentSelectionGeneration;
    bool isCurrent() => mounted && imageScope == _attachmentSelectionGeneration;
    setState(() {
      _imageLoadingPath = normalized;
      _imageReceivedBytes = 0;
      _imageTotalBytes = null;
    });
    try {
      final bytes = await loader(
        normalized,
        forceReload: forceReload,
        onProgress: (receivedBytes, totalBytes) {
          if (!isCurrent() || _imageLoadingPath != normalized) return;
          final normalizedTotal = totalBytes > 0 ? totalBytes : null;
          final received = receivedBytes < 0
              ? 0
              : normalizedTotal != null && receivedBytes > normalizedTotal
              ? normalizedTotal
              : receivedBytes;
          if (_imageReceivedBytes == received &&
              _imageTotalBytes == normalizedTotal) {
            return;
          }
          setState(() {
            _imageReceivedBytes = received;
            _imageTotalBytes = normalizedTotal;
          });
        },
      );
      if (!isCurrent()) return;
      setState(() {
        _imageReceivedBytes = bytes.length;
        _imageTotalBytes = bytes.length;
      });
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || !isCurrent()) return;
      setState(() => _imageLoadingPath = null);
      final reload = await showDialog<bool>(
        context: context,
        barrierColor: Colors.black87,
        builder: (dialogContext) => _RemoteImageDialog(
          path: normalized,
          fileName: fileName,
          bytes: bytes,
          onSave: () =>
              _saveImage(dialogContext, bytes, fileName ?? normalized),
        ),
      );
      if (mounted && reload == true && isCurrent()) {
        await _openRemoteImage(
          normalized,
          fileName: fileName,
          forceReload: true,
        );
      }
    } catch (error) {
      if (mounted && isCurrent()) {
        final message =
            normalized.startsWith('/mnt/data/') && isMissingImageFile(error)
            ? '当前服务器找不到图片：$normalized。若图片只在生成环境中，请让 AI 将它保存到服务器工作目录，再打开新链接。'
            : _displayError(error, '无法加载图片');
        _showNotice(context, message);
      }
    } finally {
      if (mounted && _imageLoadingPath == normalized) {
        setState(() => _imageLoadingPath = null);
      }
    }
  }

  Future<void> _saveImage(
    BuildContext dialogContext,
    Uint8List bytes,
    String sourceName,
  ) async {
    if (_savingImage) return;
    setState(() => _savingImage = true);
    try {
      final name = imageFileName(sourceName);
      final saved = await FilePicker.saveFile(
        dialogTitle: '保存图片',
        fileName: name,
        bytes: bytes,
      );
      if (!mounted) return;
      if (saved != null && dialogContext.mounted) {
        Navigator.of(dialogContext).pop();
        _showNotice(context, '图片已保存');
      }
    } catch (error) {
      if (mounted) _showNotice(context, _displayError(error, '保存图片失败'));
    } finally {
      if (mounted) setState(() => _savingImage = false);
    }
  }

  void _showNotice(BuildContext context, String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  void _syncDraft(AppUiState state) {
    final threadId = state.activeThread?.id;
    if (threadId == null ||
        (threadId == _syncedThreadId &&
            state.composerClearNonce == _syncedComposerClearNonce)) {
      return;
    }
    _syncedThreadId = threadId;
    _syncedComposerClearNonce = state.composerClearNonce;
    final value = state.composerDraft;
    _composerController.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
  }

  void _syncDisplayTimeline(List<TimelineEntry> timeline, String? threadId) {
    // Freezed's list view preserves the source list's identity equality. Input,
    // loading and viewport updates can therefore reuse display parsing without
    // walking every historical message again. Timeline updates replace the list.
    if (_displayTimelineSource == timeline && _rowThreadId == threadId) return;
    _displayTimelineSource = timeline;
    _rowThreadId = threadId;
    _displayTimelineRows = _displayCache
        .normalize(timeline)
        .toTimelineRenderRows();
    // Pagination can reveal more *items of the same turn*. Anchor its single
    // action to the last visible render row by protocol ID, never page index.
    final lastRowByTurn = <String, int>{};
    final rowKeys = <Key>[];
    final sourceIndexByRowKey = <Key, int>{};
    final occurrences = <String, int>{};
    var hasAgentActivity = false;
    var hasOtherRows = false;
    _latestFileChangeId = null;
    for (var i = 0; i < _displayTimelineRows.length; i++) {
      final row = _displayTimelineRows[i];
      final base = '$threadId:${row.stableKey}';
      final occurrence = occurrences[base] ?? 0;
      occurrences[base] = occurrence + 1;
      final rowKey = ValueKey('$base:$occurrence');
      rowKeys.add(rowKey);
      sourceIndexByRowKey[rowKey] = i;
      if (row is SubAgentTimelineRenderRow) {
        hasAgentActivity = true;
      } else if (row is! TimelineEntryRenderRow ||
          row.entry.kind != TimelineKind.notice) {
        hasOtherRows = true;
      }
      if (row is TimelineEntryRenderRow &&
          row.entry.kind == TimelineKind.fileChange) {
        _latestFileChangeId = row.entry.id;
      }
      final turnId = switch (row) {
        TimelineEntryRenderRow(:final entry) => entry.turnId,
        SubAgentTimelineRenderRow(:final entries) => entries.last.turnId,
        CommandTimelineRenderRow(:final entries) => entries.last.turnId,
        McpTimelineRenderRow(:final entries) => entries.last.turnId,
      };
      if (turnId.isNotEmpty) lastRowByTurn[turnId] = i;
    }
    _turnEnds = {
      for (final item in lastRowByTurn.entries) item.value: item.key,
    };
    _rowKeys = rowKeys;
    _sourceIndexByRowKey = sourceIndexByRowKey;
    _onlyAgentActivity = hasAgentActivity && !hasOtherRows;
  }

  void _syncViewport(AppUiState state, double bottomInset) {
    final threadId = state.activeThread?.id;
    final threadChanged = threadId != _viewportThreadId;
    if (threadChanged) {
      _viewportThreadId = threadId;
      _timelineSignature = null;
      _followOutput = true;
      _userDraggingTimeline = false;
      _canScrollForward = false;
      _initialBottomPending = threadId != null;
      _transcriptBottomGap = 0;
    }
    final last = state.timeline.isEmpty ? null : state.timeline.last;
    final signature = Object.hash(
      threadId,
      state.timeline.length,
      _editingMessage?.id,
      last?.id,
      last?.text.length,
      last?.output.length,
      state.aggregateDiff.length,
      state.running,
      state.loading,
      state.isThreadReadOnly,
      state.turnTiming?.startedAtMillis,
      state.turnTiming?.completedAtMillis,
      state.turnTiming?.stopped,
    );
    final transcriptChanged = signature != _timelineSignature;
    final viewportChanged = bottomInset != _lastBottomInset;
    if (!threadChanged && viewportChanged) {
      final projectedGap =
          _transcriptBottomGap - (bottomInset - _lastBottomInset);
      _transcriptBottomGap = projectedGap > 0 ? projectedGap : 0;
    }
    _timelineSignature = signature;
    _lastBottomInset = bottomInset;
    if ((!transcriptChanged && !viewportChanged && !threadChanged) ||
        _refreshing ||
        state.olderTurnsLoading) {
      return;
    }
    _scheduleBottomAnchor(threadId);
  }

  void _scheduleBottomAnchor(String? threadId) {
    if (_bottomAnchorScheduled || threadId == null) return;
    _bottomAnchorScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bottomAnchorScheduled = false;
      if (!mounted || threadId != _viewportThreadId) return;
      if (!_scrollController.hasClients ||
          !_scrollController.position.hasContentDimensions) {
        _scheduleBottomAnchor(threadId);
        return;
      }
      final current = ref.read(appControllerProvider);
      if (current.activeThread?.id != threadId) return;
      if (current.loading && current.timeline.isEmpty) return;
      final position = _scrollController.position;
      final itemsRenderObject = _transcriptItemsSliverKey.currentContext
          ?.findRenderObject();
      final itemsExtent = itemsRenderObject is RenderSliver
          ? itemsRenderObject.geometry?.scrollExtent
          : null;
      if (itemsExtent != null) {
        // A transcript that only contains collaboration activity is an
        // activity feed, not a short conversation.  Keeping the normal
        // short-session top alignment here reserves the entire remaining
        // viewport below a single sub-agent row, while the same activity is
        // already summarized in the composer panel.  Keep that row at the
        // transcript bottom so the page does not look like it stopped
        // rendering halfway through.
        final activityOnly =
            _onlyAgentActivity && current.aggregateDiff.trim().isEmpty;
        final targetGap = activityOnly
            ? 0.0
            : position.viewportDimension > itemsExtent
            ? position.viewportDimension - itemsExtent
            : 0.0;
        if ((targetGap - _transcriptBottomGap).abs() > 0.5) {
          setState(() => _transcriptBottomGap = targetGap);
          _scheduleBottomAnchor(threadId);
          return;
        }
      }
      // The scroll position is the final guard against stale follow state.
      // A scrollbar drag can bypass the gesture details reported by the
      // scrollable, so never re-anchor a non-initial viewport that is already
      // away from the transcript bottom.
      final atTranscriptBottom =
          (position.pixels - _transcriptBottomOffset).abs() <= 0.5;
      if (!_initialBottomPending && !atTranscriptBottom) {
        if (_followOutput) {
          setState(() {
            _followOutput = false;
            _userDraggingTimeline = false;
            _canScrollForward = position.extentAfter > 0.5;
          });
        }
        return;
      }
      if (!_followOutput && !_initialBottomPending) return;
      if ((position.pixels - _transcriptBottomOffset).abs() > 0.5) {
        position.jumpTo(_transcriptBottomOffset);
      }
      if (_initialBottomPending) {
        setState(() {
          _initialBottomPending = false;
          _followOutput = true;
          _canScrollForward = false;
        });
      }
    });
  }

  void _onTranscriptScroll(ScrollNotification notification) {
    var userDragging = _userDraggingTimeline;
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      userDragging = true;
    } else if (notification is ScrollUpdateNotification &&
        notification.dragDetails != null) {
      userDragging = true;
    }

    final canScrollForward = notification.metrics.extentAfter > 0.5;
    final preserveFollowState = notification.metrics.outOfRange || _refreshing;
    var followOutput = preserveFollowState
        ? _followOutput
        : updatedFollowOutput(
            current: _followOutput,
            userDragging: userDragging,
            canScrollForward: canScrollForward,
          );
    if (notification is ScrollEndNotification ||
        notification is UserScrollNotification &&
            notification.direction == ScrollDirection.idle) {
      userDragging = false;
      if (!preserveFollowState) {
        followOutput = updatedFollowOutput(
          current: followOutput,
          userDragging: false,
          canScrollForward: canScrollForward,
        );
      }
    }
    if (followOutput == _followOutput &&
        userDragging == _userDraggingTimeline &&
        canScrollForward == _canScrollForward) {
      return;
    }
    void applyScrollState() {
      if (!mounted) return;
      setState(() {
        _followOutput = followOutput;
        _userDraggingTimeline = userDragging;
        _canScrollForward = canScrollForward;
      });
    }

    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => applyScrollState());
    } else {
      applyScrollState();
    }
  }

  void _pauseFollowOutputForSelection() {
    if (!_followOutput || _initialBottomPending) return;
    setState(() {
      _followOutput = false;
      _userDraggingTimeline = false;
    });
  }

  Future<void> _loadOlder(AppController controller, AppUiState source) async {
    if (_refreshing || !_onConversation(source)) return;
    setState(() {
      _refreshing = true;
      _followOutput = false;
    });
    try {
      await WidgetsBinding.instance.endOfFrame;
      if (!_onConversation(source)) return;
      await controller.loadOlderTurns();
      if (!mounted) return;
      await WidgetsBinding.instance.endOfFrame;
    } finally {
      if (mounted) {
        setState(() {
          _refreshing = false;
        });
      }
    }
  }

  void _preparePagination() {
    if (_refreshing) return;
    if (!_scrollController.hasClients) return;
    final position = _scrollController.position;
    final overscroll = (position.minScrollExtent - position.pixels)
        .clamp(0.0, double.infinity)
        .toDouble();
    if (overscroll > 0.5) {
      position.jumpTo(position.minScrollExtent);
    }
  }

  void _jumpToBottom() {
    if (!_scrollController.hasClients) return;
    setState(() => _followOutput = true);
    unawaited(
      _scrollController.animateTo(
        _transcriptBottomOffset,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      ),
    );
  }

  void _openDiff(FileChange change) {
    unawaited(
      Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (context) => _DiffScreen(change: change),
        ),
      ),
    );
  }

  Future<void> _showModelSheet(BuildContext context, AppUiState state) async {
    if (!state.activeAgentCapabilities.models) return;
    _composerFocus.unfocus();
    final manageModels = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) =>
          const _ThreadMutationRouteGuard(child: _ModelSelectionSheet()),
    );
    if (manageModels == true &&
        mounted &&
        !ref.read(appControllerProvider).isThreadReadOnly) {
      await showModalBottomSheet<void>(
        context: this.context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (context) =>
            const _ThreadMutationRouteGuard(child: _ModelManagerSheet()),
      );
    }
  }
}

Future<List<XFile>> pickCompressedGalleryImages(
  ImagePicker picker, {
  required int limit,
}) => picker.pickMultiImage(
  maxWidth: imageAttachmentMaxDimension,
  maxHeight: imageAttachmentMaxDimension,
  imageQuality: imageAttachmentQuality,
  limit: limit,
  requestFullMetadata: false,
);

Future<XFile?> takeCompressedPhoto(ImagePicker picker) => picker.pickImage(
  source: ImageSource.camera,
  maxWidth: imageAttachmentMaxDimension,
  maxHeight: imageAttachmentMaxDimension,
  imageQuality: imageAttachmentQuality,
  requestFullMetadata: false,
);

Future<LocalAttachmentUpload> imagePickerAttachment(XFile image) async {
  final length = await image.length();
  if (length <= 0) throw StateError('图片为空');
  if (length > maxLocalAttachmentBytes) {
    throw StateError('压缩后的图片不能超过 20 MB');
  }
  final bytes = await image.readAsBytes();
  if (bytes.isEmpty) throw StateError('图片为空');
  return LocalAttachmentUpload(
    name: image.name,
    bytes: bytes,
    mimeType: attachmentMimeType(image.name, forceImage: true),
  );
}

Future<LocalAttachmentUpload> cameraPhotoAttachment(XFile photo) =>
    imagePickerAttachment(photo);

bool shouldDismissWorkKeyboard(AppLifecycleState state) =>
    state != AppLifecycleState.resumed;

bool updatedFollowOutput({
  required bool current,
  required bool userDragging,
  required bool canScrollForward,
}) {
  if (!canScrollForward) return true;
  if (userDragging) return false;
  return current;
}

class _ModelSelectionSheet extends ConsumerWidget {
  const _ModelSelectionSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(appControllerProvider);
    final controller = ref.read(appControllerProvider.notifier);
    final selected = selectedAgentModel(state.models, state.selectedModel);
    final efforts = state.activeAgentCapabilities.reasoningEffort
        ? effectiveReasoningEfforts(selected, state.activeAgent)
        : const <String>[];
    final persistentAvailable =
        state.activeAgent == AgentKind.codex && efforts.contains('persistent');
    final standardEfforts = _standardEfforts(efforts);
    final resetEffort = selected == null || standardEfforts.isEmpty
        ? null
        : _fallbackStandardEffort(selected);
    final maximumHeight = MediaQuery.sizeOf(context).height * 0.72;
    return SafeArea(
      child: SizedBox(
        height: maximumHeight.clamp(320, 620).toDouble(),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 8, 6),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      '模型',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('manage-models'),
                    tooltip: '管理模型',
                    onPressed: () => Navigator.of(context).pop(true),
                    icon: const Icon(Icons.settings_outlined),
                  ),
                ],
              ),
            ),
            Expanded(
              child: state.models.isEmpty
                  ? const Center(
                      child: Text(
                        '暂无可用模型',
                        style: TextStyle(color: codexMuted),
                      ),
                    )
                  : ListView.builder(
                      itemCount: state.models.length,
                      itemBuilder: (context, index) {
                        final model = state.models[index];
                        final selectedModel =
                            identical(model, selected) ||
                            model.id == selected?.id;
                        final wireName = agentModelWireName(model);
                        final displayName = model.displayName.trim().isEmpty
                            ? wireName
                            : model.displayName.trim();
                        final description = model.description.trim();
                        final capability = modelCapabilityLabel(model);
                        final hasDetails =
                            wireName != displayName ||
                            description.isNotEmpty ||
                            capability.isNotEmpty;
                        return ListTile(
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 3,
                          ),
                          title: Text(displayName),
                          subtitle: hasDetails
                              ? Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (wireName != displayName)
                                      Text(
                                        wireName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    if (description.isNotEmpty)
                                      Text(
                                        description,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    if (capability.isNotEmpty) Text(capability),
                                  ],
                                )
                              : null,
                          trailing: selectedModel
                              ? const Icon(
                                  Icons.check_circle,
                                  size: 19,
                                  color: codexGreen,
                                )
                              : null,
                          onTap: wireName.isEmpty
                              ? null
                              : () => controller.selectThreadModel(
                                  wireName,
                                  effort: model.defaultEffort,
                                ),
                        );
                      },
                    ),
            ),
            if (standardEfforts.isNotEmpty || persistentAvailable)
              Container(
                decoration: const BoxDecoration(
                  color: codexSurface,
                  border: Border(top: BorderSide(color: codexBorder)),
                ),
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                child: ReasoningEffortSelector(
                  key: ValueKey(state.selectedModel),
                  value:
                      state.selectedEffort ??
                      (state.activeAgent == AgentKind.codex
                          ? resetEffort
                          : null) ??
                      '',
                  options: standardEfforts,
                  labelBuilder: reasoningEffortDisplayLabel,
                  headerLabel: '思考强度',
                  modelLabel: selected == null
                      ? null
                      : modelSelectionLabel([selected], selected.id, null),
                  resetValue: resetEffort,
                  onReset: resetEffort == null
                      ? null
                      : () => controller.selectThreadEffort(resetEffort),
                  persistentAvailable: persistentAvailable,
                  onChanged: controller.selectThreadEffort,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ModelEditorRequest {
  const _ModelEditorRequest({
    this.originalModelId,
    this.definition,
    this.remoteModel = false,
  });

  final String? originalModelId;
  final CustomModelDefinition? definition;
  final bool remoteModel;
}

class _ModelManagerSheet extends ConsumerWidget {
  const _ModelManagerSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(appControllerProvider);
    final controller = ref.read(appControllerProvider.notifier);
    ServerProfile? profile;
    for (final candidate in state.profiles) {
      if (candidate.id == state.selectedProfileId) {
        profile = candidate;
        break;
      }
    }
    final settings = profile?.modelSettings(state.activeAgent);
    final storedModels =
        settings?.customModels ?? const <CustomModelDefinition>[];
    final customModels = state.activeAgent == AgentKind.codex
        ? storedModels
        : editableCustomModelDefinitions(state.models, storedModels);
    final remoteModels = state.models
        .where((model) => !model.isCustom)
        .toList(growable: false);
    final hiddenModelIds = settings?.hiddenModelIds ?? const <String>[];
    final screenHeight = MediaQuery.sizeOf(context).height;
    final height = (screenHeight * 0.82).clamp(420.0, 760.0);

    return SafeArea(
      child: SizedBox(
        height: height,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '模型管理',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const Text(
                          '仅影响当前服务器',
                          style: TextStyle(color: codexMuted, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('add-custom-model'),
                    onPressed: customModels.length >= maxCustomModels
                        ? null
                        : () => _showEditor(
                            context,
                            ref,
                            const _ModelEditorRequest(),
                            customModels,
                            state,
                          ),
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('新增模型'),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: codexBorder),
            Expanded(
              child:
                  customModels.isEmpty &&
                      remoteModels.isEmpty &&
                      hiddenModelIds.isEmpty
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: 24),
                        child: Text(
                          '暂无模型，可新增模型或重新连接服务器刷新远端列表',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: codexMuted),
                        ),
                      ),
                    )
                  : ListView(
                      padding: const EdgeInsets.only(bottom: 18),
                      children: [
                        if (customModels.isNotEmpty) ...[
                          const _ModelSectionTitle('自定义模型'),
                          for (final definition in customModels)
                            _CustomModelRow(
                              definition: definition,
                              showApiProtocol: state
                                  .activeAgentCapabilities
                                  .modelApiProtocols
                                  .isNotEmpty,
                              onEdit: () => _showEditor(
                                context,
                                ref,
                                _ModelEditorRequest(
                                  originalModelId: definition.modelId,
                                  definition: definition,
                                ),
                                customModels,
                                state,
                              ),
                              onDelete: () => _confirmDelete(
                                context,
                                controller,
                                definition,
                              ),
                            ),
                        ],
                        if (remoteModels.isNotEmpty) ...[
                          _ModelSectionTitle(
                            state.activeAgent == AgentKind.codex
                                ? 'Codex 内置模型'
                                : '远端模型',
                          ),
                          for (final model in remoteModels)
                            _RemoteModelRow(
                              model: model,
                              onEdit: () => _showEditor(
                                context,
                                ref,
                                _ModelEditorRequest(
                                  originalModelId: agentModelWireName(model),
                                  remoteModel: true,
                                  definition: CustomModelDefinition(
                                    modelId: agentModelWireName(model),
                                    displayName: model.displayName,
                                    contextWindowTokens:
                                        model.contextWindowTokens,
                                    maxOutputTokens: model.maxOutputTokens,
                                    apiProtocol:
                                        model.apiProtocol ??
                                        ModelApiProtocol.chatCompletions,
                                  ),
                                ),
                                customModels,
                                state,
                              ),
                              onHide: () => controller.setModelHidden(
                                agentModelWireName(model),
                                true,
                              ),
                            ),
                        ],
                        if (hiddenModelIds.isNotEmpty) ...[
                          const _ModelSectionTitle('已隐藏模型'),
                          for (final modelId in hiddenModelIds)
                            ListTile(
                              contentPadding: const EdgeInsets.only(
                                left: 20,
                                right: 8,
                              ),
                              title: Text(
                                modelId,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              trailing: IconButton(
                                tooltip: '显示模型',
                                onPressed: () =>
                                    controller.setModelHidden(modelId, false),
                                icon: const Icon(Icons.visibility_outlined),
                              ),
                            ),
                        ],
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showEditor(
    BuildContext context,
    WidgetRef ref,
    _ModelEditorRequest request,
    List<CustomModelDefinition> customModels,
    AppUiState state,
  ) async {
    final definition = await showDialog<CustomModelDefinition>(
      context: context,
      builder: (context) => _ThreadMutationRouteGuard(
        child: _CustomModelEditorDialog(
          request: request,
          existingModelIds: customModels
              .map((model) => model.modelId)
              .toList(growable: false),
          modelApiProtocols: state.activeAgentCapabilities.modelApiProtocols,
          canFetchApiModels: state.activeAgentCapabilities.globalSettings,
        ),
      ),
    );
    if (definition == null || !context.mounted) return;
    ref
        .read(appControllerProvider.notifier)
        .saveCustomModel(request.originalModelId, definition);
  }

  Future<void> _confirmDelete(
    BuildContext context,
    AppController controller,
    CustomModelDefinition definition,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => _ThreadMutationRouteGuard(
        child: AlertDialog(
          title: const Text('删除自定义模型？'),
          content: Text(
            definition.displayName.trim().isEmpty
                ? definition.modelId
                : definition.displayName,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(
                '删除',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          ],
        ),
      ),
    );
    if (confirmed == true && context.mounted) {
      controller.deleteCustomModel(definition.modelId);
    }
  }
}

class _ModelSectionTitle extends StatelessWidget {
  const _ModelSectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 15, 20, 5),
    child: Text(
      text,
      style: Theme.of(
        context,
      ).textTheme.labelLarge?.copyWith(color: codexMuted),
    ),
  );
}

class _CustomModelRow extends StatelessWidget {
  const _CustomModelRow({
    required this.definition,
    required this.showApiProtocol,
    required this.onEdit,
    required this.onDelete,
  });

  final CustomModelDefinition definition;
  final bool showApiProtocol;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final displayName = definition.displayName.trim().isEmpty
        ? definition.modelId
        : definition.displayName.trim();
    final details = _modelCapabilityText(
      definition.contextWindowTokens,
      definition.maxOutputTokens,
    );
    return ListTile(
      contentPadding: const EdgeInsets.only(left: 20, right: 4),
      title: Text(displayName),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (displayName != definition.modelId)
            Text(
              definition.modelId,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          if (showApiProtocol) Text(definition.apiProtocol.label),
          if (details.isNotEmpty) Text(details),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '编辑自定义模型',
            onPressed: onEdit,
            icon: const Icon(Icons.edit_outlined),
          ),
          IconButton(
            tooltip: '删除自定义模型',
            onPressed: onDelete,
            icon: const Icon(Icons.delete_outline, color: codexRed),
          ),
        ],
      ),
    );
  }
}

class _RemoteModelRow extends StatelessWidget {
  const _RemoteModelRow({
    required this.model,
    required this.onHide,
    required this.onEdit,
  });

  final AgentModel model;
  final VoidCallback onHide;
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final wireName = agentModelWireName(model);
    final displayName = model.displayName.trim().isEmpty
        ? wireName
        : model.displayName.trim();
    final details = _modelCapabilityText(
      model.contextWindowTokens,
      model.maxOutputTokens,
    );
    return ListTile(
      contentPadding: const EdgeInsets.only(left: 20, right: 8),
      title: Text(displayName),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (wireName != displayName)
            Text(wireName, maxLines: 1, overflow: TextOverflow.ellipsis),
          if (details.isNotEmpty) Text(details),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '编辑模型',
            onPressed: onEdit,
            icon: const Icon(Icons.edit_outlined),
          ),
          IconButton(
            tooltip: '隐藏模型',
            onPressed: onHide,
            icon: const Icon(Icons.visibility_off_outlined),
          ),
        ],
      ),
    );
  }
}

String _modelCapabilityText(int contextWindowTokens, int maxOutputTokens) {
  final details = <String>[
    if (contextWindowTokens > 0)
      '上下文 ${formatModelTokenLimit(contextWindowTokens)}',
    if (maxOutputTokens > 0) '输出 ${formatModelTokenLimit(maxOutputTokens)}',
  ];
  return details.join(' · ');
}

class _CustomModelEditorDialog extends ConsumerStatefulWidget {
  const _CustomModelEditorDialog({
    required this.request,
    required this.existingModelIds,
    required this.modelApiProtocols,
    required this.canFetchApiModels,
  });

  final _ModelEditorRequest request;
  final List<String> existingModelIds;
  final List<ModelApiProtocol> modelApiProtocols;
  final bool canFetchApiModels;

  @override
  ConsumerState<_CustomModelEditorDialog> createState() =>
      _CustomModelEditorDialogState();
}

class _CustomModelEditorDialogState
    extends ConsumerState<_CustomModelEditorDialog> {
  late final TextEditingController _modelIdController;
  late final TextEditingController _displayNameController;
  late final TextEditingController _contextWindowController;
  late final TextEditingController _maxOutputController;
  late ModelApiProtocol _apiProtocol;

  @override
  void initState() {
    super.initState();
    final definition =
        widget.request.definition ?? const CustomModelDefinition();
    _modelIdController = TextEditingController(text: definition.modelId);
    _displayNameController = TextEditingController(
      text: definition.displayName,
    );
    _contextWindowController = TextEditingController(
      text: definition.contextWindowTokens > 0
          ? '${definition.contextWindowTokens}'
          : '',
    );
    _maxOutputController = TextEditingController(
      text: definition.maxOutputTokens > 0
          ? '${definition.maxOutputTokens}'
          : '',
    );
    _apiProtocol = widget.modelApiProtocols.contains(definition.apiProtocol)
        ? definition.apiProtocol
        : widget.modelApiProtocols.isNotEmpty
        ? widget.modelApiProtocols.first
        : definition.apiProtocol;
    for (final controller in <TextEditingController>[
      _modelIdController,
      _displayNameController,
      _contextWindowController,
      _maxOutputController,
    ]) {
      controller.addListener(_rebuild);
    }
  }

  @override
  void dispose() {
    for (final controller in <TextEditingController>[
      _modelIdController,
      _displayNameController,
      _contextWindowController,
      _maxOutputController,
    ]) {
      controller
        ..removeListener(_rebuild)
        ..dispose();
    }
    super.dispose();
  }

  void _rebuild() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(appControllerProvider);
    final modelId = _modelIdController.text.trim();
    final contextText = _contextWindowController.text.trim();
    final maxOutputText = _maxOutputController.text.trim();
    final contextValue = contextText.isEmpty ? 0 : int.tryParse(contextText);
    final maxOutputValue = maxOutputText.isEmpty
        ? 0
        : int.tryParse(maxOutputText);
    final invalidContext =
        contextValue == null ||
        contextValue < 0 ||
        contextValue > maxModelTokenLimit;
    final invalidMaxOutput =
        maxOutputValue == null ||
        maxOutputValue < 0 ||
        maxOutputValue > maxModelTokenLimit;
    final duplicateId =
        modelId.isNotEmpty &&
        modelId != widget.request.originalModelId?.trim() &&
        widget.existingModelIds.any((id) => id.trim() == modelId);
    final modelIdValid =
        modelId.isNotEmpty &&
        modelId.length <= maxCustomModelIdChars &&
        RegExp(r'^[A-Za-z0-9._:/@+\-]+$').hasMatch(modelId);
    final displayNameValid = isValidCustomModelDisplayName(
      _displayNameController.text,
    );
    final canSave =
        modelIdValid &&
        !duplicateId &&
        !invalidContext &&
        !invalidMaxOutput &&
        displayNameValid;
    final loadingApiModels =
        state.apiModelOptionsLoading &&
        state.apiModelOptionsProfileId == state.selectedProfileId;

    return AlertDialog(
      key: const ValueKey('custom-model-editor'),
      scrollable: true,
      title: Text(widget.request.originalModelId == null ? '新增模型' : '编辑模型'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('custom-model-id'),
                    controller: _modelIdController,
                    readOnly: widget.request.remoteModel,
                    autofocus: !widget.request.remoteModel,
                    maxLength: maxCustomModelIdChars,
                    decoration: InputDecoration(
                      labelText: '模型 ID',
                      errorText: duplicateId
                          ? '已有相同的自定义模型 ID'
                          : modelId.isNotEmpty && !modelIdValid
                          ? '仅支持字母、数字及 . _ - / : @ +'
                          : null,
                    ),
                  ),
                ),
                if (widget.canFetchApiModels &&
                    !widget.request.remoteModel) ...[
                  const SizedBox(width: 8),
                  SizedBox(
                    height: 56,
                    child: OutlinedButton.icon(
                      key: const ValueKey('fetch-api-models'),
                      onPressed: loadingApiModels ? null : _pickApiModel,
                      icon: loadingApiModels
                          ? const SizedBox.square(
                              dimension: 17,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.refresh, size: 18),
                      label: const Text('获取'),
                    ),
                  ),
                ],
              ],
            ),
            if (widget.modelApiProtocols.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text('API 协议', style: Theme.of(context).textTheme.labelLarge),
              const SizedBox(height: 7),
              SegmentedButton<ModelApiProtocol>(
                segments: [
                  for (final protocol in widget.modelApiProtocols)
                    ButtonSegment<ModelApiProtocol>(
                      value: protocol,
                      label: Text(protocol.label),
                    ),
                ],
                selected: {_apiProtocol},
                showSelectedIcon: false,
                onSelectionChanged: (selection) =>
                    setState(() => _apiProtocol = selection.first),
              ),
              const SizedBox(height: 12),
            ],
            TextField(
              key: const ValueKey('custom-model-display-name'),
              controller: _displayNameController,
              maxLength: maxCustomModelNameChars,
              decoration: InputDecoration(
                labelText: '显示名称（可选）',
                errorText: displayNameValid ? null : '显示名称过长或包含控制字符',
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('custom-model-context-window'),
              controller: _contextWindowController,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: '上下文长度（tokens，可选）',
                helperText: state.activeAgent == AgentKind.claudeCode
                    ? '仅作为模型容量参考；占用圆环使用 Claude Code 返回的实际窗口，不修改上下文容量或压缩阈值'
                    : '保存为当前服务器的模型配置；不会扩大模型实际支持的容量',
                helperMaxLines: 4,
                errorText: invalidContext
                    ? '请输入 0 到 $maxModelTokenLimit 的整数'
                    : null,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('custom-model-max-output'),
              controller: _maxOutputController,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: '最大输出长度（tokens，可选）',
                helperText: state.activeAgent == AgentKind.claudeCode
                    ? '仅保存模型说明；实际输出上限由 Claude Code 和服务端决定'
                    : null,
                helperMaxLines: 3,
                errorText: invalidMaxOutput
                    ? '请输入 0 到 $maxModelTokenLimit 的整数'
                    : null,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('save-custom-model'),
          onPressed: canSave
              ? () => Navigator.of(context).pop(
                  CustomModelDefinition(
                    modelId: modelId,
                    displayName: _displayNameController.text.trim(),
                    contextWindowTokens: contextValue,
                    maxOutputTokens: maxOutputValue,
                    apiProtocol: _apiProtocol,
                  ),
                )
              : null,
          child: const Text('保存'),
        ),
      ],
    );
  }

  Future<void> _pickApiModel() async {
    final option = await showDialog<ApiModelOption>(
      context: context,
      builder: (context) =>
          const _ThreadMutationRouteGuard(child: _ApiModelPickerDialog()),
    );
    if (option == null || !mounted) return;
    final selection = applyApiModelOption(
      option,
      currentDisplayName: _displayNameController.text,
      currentContextWindow: _contextWindowController.text,
      currentMaxOutput: _maxOutputController.text,
    );
    _modelIdController.text = selection.modelId;
    _displayNameController.text = selection.displayName;
    _contextWindowController.text = selection.contextWindow;
    _maxOutputController.text = selection.maxOutput;
  }
}

class _ApiModelPickerDialog extends ConsumerStatefulWidget {
  const _ApiModelPickerDialog();

  @override
  ConsumerState<_ApiModelPickerDialog> createState() =>
      _ApiModelPickerDialogState();
}

class _ApiModelPickerDialogState extends ConsumerState<_ApiModelPickerDialog> {
  final TextEditingController _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(
          ref.read(appControllerProvider.notifier).fetchApiModelOptions(),
        );
      }
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(appControllerProvider);
    final profileMatches =
        state.apiModelOptionsProfileId == state.selectedProfileId;
    final loading = profileMatches && state.apiModelOptionsLoading;
    final error = profileMatches ? state.apiModelOptionsError : null;
    final options = profileMatches
        ? filterApiModelOptions(state.apiModelOptions, _searchController.text)
        : const <ApiModelOption>[];
    final availableHeight =
        MediaQuery.sizeOf(context).height -
        MediaQuery.viewInsetsOf(context).bottom -
        180;
    final contentHeight = availableHeight.clamp(260.0, 480.0);
    final contentWidth = (MediaQuery.sizeOf(context).width - 80).clamp(
      0.0,
      520.0,
    );

    return AlertDialog(
      key: const ValueKey('api-model-picker'),
      title: const Text('选择 API 模型'),
      content: SizedBox(
        width: contentWidth,
        height: contentHeight,
        child: loading
            ? const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(strokeWidth: 2),
                    SizedBox(height: 12),
                    Text('正在获取模型'),
                  ],
                ),
              )
            : error != null
            ? Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.error_outline, color: codexRed, size: 28),
                    const SizedBox(height: 10),
                    Text(error, textAlign: TextAlign.center),
                    const SizedBox(height: 14),
                    OutlinedButton.icon(
                      onPressed: () => unawaited(
                        ref
                            .read(appControllerProvider.notifier)
                            .fetchApiModelOptions(),
                      ),
                      icon: const Icon(Icons.refresh),
                      label: const Text('重新获取'),
                    ),
                  ],
                ),
              )
            : Column(
                children: [
                  TextField(
                    key: const ValueKey('api-model-search'),
                    controller: _searchController,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      labelText: '筛选模型',
                      prefixIcon: Icon(Icons.search),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: options.isEmpty
                        ? Center(
                            child: Text(
                              state.apiModelOptions.isEmpty
                                  ? 'API 未返回可用模型'
                                  : '没有匹配的模型',
                              style: const TextStyle(color: codexMuted),
                            ),
                          )
                        : ListView.builder(
                            itemCount: options.length,
                            itemBuilder: (context, index) {
                              final option = options[index];
                              final displayName =
                                  option.displayName.trim().isEmpty
                                  ? option.modelId
                                  : option.displayName.trim();
                              final capability = _modelCapabilityText(
                                option.contextWindowTokens,
                                option.maxOutputTokens,
                              );
                              return ListTile(
                                title: Text(displayName),
                                subtitle:
                                    displayName == option.modelId &&
                                        capability.isEmpty
                                    ? null
                                    : Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          if (displayName != option.modelId)
                                            Text(
                                              option.modelId,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          if (capability.isNotEmpty)
                                            Text(capability),
                                        ],
                                      ),
                                onTap: () => Navigator.of(context).pop(option),
                              );
                            },
                          ),
                  ),
                ],
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class _ApprovalPanel extends StatefulWidget {
  const _ApprovalPanel({
    super.key,
    required this.prompt,
    required this.submitting,
    required this.onAnswer,
  });

  final ApprovalPrompt prompt;
  final bool submitting;
  final Future<void> Function(bool accept, {Map<String, String> answers})
  onAnswer;

  @override
  State<_ApprovalPanel> createState() => _ApprovalPanelState();
}

class _ApprovalPanelState extends State<_ApprovalPanel> {
  final Map<String, String> _answers = <String, String>{};

  @override
  Widget build(BuildContext context) {
    final prompt = widget.prompt;
    return Material(
      color: codexRaised,
      child: Container(
        width: double.infinity,
        constraints: const BoxConstraints(maxHeight: 300),
        padding: const EdgeInsets.fromLTRB(14, 11, 14, 10),
        decoration: const BoxDecoration(
          border: Border(top: BorderSide(color: codexBorder)),
        ),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.pan_tool_alt_outlined, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      prompt.title,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  if (widget.submitting)
                    const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                ],
              ),
              const SizedBox(height: 7),
              Text(prompt.detail),
              if (prompt.command.isNotEmpty) ...[
                const SizedBox(height: 7),
                _CodeBlock(prompt.command),
              ],
              for (final question in prompt.questions) ...[
                const SizedBox(height: 9),
                Text(
                  question.question.isEmpty
                      ? question.header
                      : question.question,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (question.options.isNotEmpty)
                  Wrap(
                    spacing: 6,
                    children: [
                      for (final option in question.options)
                        ChoiceChip(
                          label: Text(option.label),
                          selected: _answers[question.id] == option.label,
                          onSelected: widget.submitting
                              ? null
                              : (selected) => setState(() {
                                  if (selected) {
                                    _answers[question.id] = option.label;
                                  }
                                }),
                        ),
                    ],
                  )
                else
                  TextField(
                    obscureText: question.isSecret,
                    enabled: !widget.submitting,
                    onChanged: (value) => _answers[question.id] = value,
                    decoration: InputDecoration(
                      hintText: question.header.isEmpty
                          ? '请输入'
                          : question.header,
                    ),
                  ),
              ],
              const SizedBox(height: 9),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: widget.submitting
                        ? null
                        : () => widget.onAnswer(false),
                    child: const Text('拒绝'),
                  ),
                  const SizedBox(width: 7),
                  FilledButton(
                    onPressed: widget.submitting
                        ? null
                        : () => widget.onAnswer(true, answers: _answers),
                    child: Text(
                      prompt.kind == ApprovalKind.userInput ? '提交' : '批准',
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Transcript extends StatelessWidget {
  const _Transcript({
    required this.state,
    required this.rows,
    required this.rowKeys,
    required this.sourceIndexByRowKey,
    required this.latestFileChangeId,
    required this.turnEnds,
    required this.showTurnActions,
    required this.showFork,
    required this.editing,
    required this.buildUserMessage,
    required this.canCopyAtTurn,
    required this.onCopyAtTurn,
    required this.canForkAtTurn,
    required this.onForkAtTurn,
    required this.onRepair,
    required this.controller,
    required this.onOpenImage,
    required this.imageLoadingPath,
    required this.onOpenRemoteFile,
    required this.onOpenDiff,
    required this.onSaveImage,
    required this.onOpenSubAgent,
    required this.onRefresh,
    required this.onRefreshStart,
    required this.onScrollNotification,
    required this.onTextSelectionChanged,
    required this.initialBottomPending,
    required this.paginationViewportKey,
    required this.transcriptItemsSliverKey,
    required this.bottomGap,
    required this.showJumpToBottom,
    required this.onJumpToBottom,
    required this.onReview,
    required this.onRollback,
  });

  final AppUiState state;
  final List<TimelineRenderRow> rows;
  final List<Key> rowKeys;
  final Map<Key, int> sourceIndexByRowKey;
  final String? latestFileChangeId;
  final Map<int, String> turnEnds;
  final bool Function(String)? showTurnActions;
  final bool showFork;
  final bool editing;
  final Widget Function(TimelineEntry, Widget?) buildUserMessage;
  final bool Function(String) canCopyAtTurn;
  final ValueChanged<String> onCopyAtTurn;
  final bool Function(String) canForkAtTurn;
  final ValueChanged<String> onForkAtTurn;
  final VoidCallback? onRepair;
  final ScrollController controller;
  final _OpenRemoteImage onOpenImage;
  final String? imageLoadingPath;
  final Future<void> Function(String path) onOpenRemoteFile;
  final ValueChanged<FileChange> onOpenDiff;
  final _SaveMcpImage onSaveImage;
  final void Function(String threadId, String agentName) onOpenSubAgent;
  final Future<void> Function()? onRefresh;
  final VoidCallback onRefreshStart;
  final ValueChanged<ScrollNotification> onScrollNotification;
  final VoidCallback onTextSelectionChanged;
  final bool initialBottomPending;
  final GlobalKey paginationViewportKey;
  final GlobalKey transcriptItemsSliverKey;
  final double bottomGap;
  final bool showJumpToBottom;
  final VoidCallback onJumpToBottom;
  final Future<void> Function() onReview;
  final Future<void> Function() onRollback;

  @override
  Widget build(BuildContext context) {
    final canOpenSubAgents =
        state.activeAgentCapabilities.subAgents &&
        !state.loading &&
        (state.isThreadReadOnly ||
            (!state.submitting && state.approvalQueue.isEmpty));
    Widget buildRow(TimelineRenderRow row, {Widget? leadingActions}) =>
        switch (row) {
          TimelineEntryRenderRow(:final entry)
              when entry.kind == TimelineKind.userMessage =>
            buildUserMessage(entry, leadingActions),
          TimelineEntryRenderRow(:final entry) => _TimelineCard(
            entry: entry,
            onOpenImage: onOpenImage,
            imageLoadingPath: imageLoadingPath,
            onOpenRemoteFile: onOpenRemoteFile,
            onOpenDiff: onOpenDiff,
            canReview:
                !state.isThreadReadOnly &&
                entry.kind == TimelineKind.fileChange &&
                entry.changes.isNotEmpty &&
                state.activeAgentCapabilities.reviewChanges &&
                !state.loading &&
                !state.submitting &&
                !state.running,
            canRollback:
                !state.isThreadReadOnly &&
                entry.id == latestFileChangeId &&
                entry.changes.isNotEmpty &&
                state.activeAgentCapabilities.rollbackThread &&
                !state.loading &&
                !state.submitting &&
                !state.running,
            onReview: onReview,
            onRollback: onRollback,
            onTextSelectionChanged: onTextSelectionChanged,
          ),
          McpTimelineRenderRow(:final entries) => _McpTimelineGroup(
            entries: entries,
            onSaveImage: onSaveImage,
            onTextSelectionChanged: onTextSelectionChanged,
          ),
          CommandTimelineRenderRow(:final entries) => _CommandTimelineGroup(
            entries: entries,
            onTextSelectionChanged: onTextSelectionChanged,
          ),
          SubAgentTimelineRenderRow(:final entries) =>
            _SubAgentActivityGroupBlock(
              entries: entries,
              enabled: canOpenSubAgents,
              onOpenSubAgent: onOpenSubAgent,
            ),
        };

    String? actionsAt(int index) {
      final id = turnEnds[index];
      return id != null && showTurnActions?.call(id) == true ? id : null;
    }

    bool isOutgoing(int index) {
      if (index < 0 || index >= rows.length) return false;
      final row = rows[index];
      return row is TimelineEntryRenderRow &&
          row.entry.kind == TimelineKind.userMessage;
    }

    Widget buildActions(String id) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          key: ValueKey('copy-turn-$id'),
          tooltip: '复制本轮回复',
          style: _turnActionStyle,
          onPressed: canCopyAtTurn(id) ? () => onCopyAtTurn(id) : null,
          icon: const Icon(Icons.copy_outlined, size: _turnActionIconSize),
        ),
        if (showFork)
          IconButton(
            key: ValueKey('fork-turn-$id'),
            tooltip: '从此处分叉',
            style: _turnActionStyle,
            onPressed: canForkAtTurn(id) ? () => onForkAtTurn(id) : null,
            icon: const _TurnForkIcon(),
          ),
      ],
    );

    final lastRow = rows.lastOrNull;
    final showRepair =
        onRepair != null &&
        lastRow is TimelineEntryRenderRow &&
        isCodexFailure(lastRow.entry) &&
        isMissingPreviousResponse(lastRow.entry.text);
    final trailingItems = <Widget>[];
    if (state.aggregateDiff.trim().isNotEmpty) {
      final aggregate = FileChange(
        path: '工作区差异',
        kind: 'diff',
        diff: state.aggregateDiff,
      );
      trailingItems.add(
        _AggregateDiffTimelineCard(
          key: const ValueKey('aggregate-diff'),
          change: aggregate,
          onOpen: () => onOpenDiff(aggregate),
        ),
      );
    }
    final threadId = state.activeThread?.id;
    final timing = state.turnTiming?.threadId == threadId
        ? state.turnTiming
        : null;
    final showTiming = state.running || timing?.completedAtMillis != null;
    if (showTiming) {
      trailingItems.add(
        _TurnTimingFooter(
          key: const ValueKey('turn-timing-footer'),
          state: state,
          timing: timing,
        ),
      );
    }
    trailingItems.add(
      KeyedSubtree(
        key: const ValueKey('transcript-tail-spacer'),
        child: SizedBox(height: state.running ? 2 : 6),
      ),
    );
    final itemCount = rows.length + trailingItems.length;

    Widget buildItemsSliver() {
      return SliverPadding(
        key: transcriptItemsSliverKey,
        padding: const EdgeInsets.only(
          left: 9,
          right: 9,
          top: _transcriptVerticalPadding,
        ),
        sliver: ReadingAnchorSliverList(
          key: ValueKey(state.activeThread?.id),
          preserveReadingPosition: () =>
              !initialBottomPending &&
              controller.hasClients &&
              controller.position.pixels < -0.5,
          delegate: SliverChildBuilderDelegate(
            (context, index) {
              final sourceIndex = itemCount - index - 1;
              // The processing strip is adjacent to the composer, not another
              // message card. Avoid stacking normal message gaps around it.
              final beforeProcessing = state.running && index == 2;
              final isProcessing = state.running && index == 1;
              final turnId = actionsAt(sourceIndex);
              // An adjacent outgoing bubble hosts the previous turn's actions.
              // Keep each message in its own keyed sliver item for scroll anchoring.
              final leadingId = isOutgoing(sourceIndex)
                  ? actionsAt(sourceIndex - 1)
                  : null;
              return Padding(
                key: sourceIndex < rows.length
                    ? rowKeys[sourceIndex]
                    : trailingItems[sourceIndex - rows.length].key,
                padding: EdgeInsets.only(
                  bottom: index == 0 || isProcessing
                      ? 0
                      : turnId != null
                      ? 2
                      : beforeProcessing
                      ? 4
                      : 10,
                ),
                child: sourceIndex < rows.length
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          buildRow(
                            rows[sourceIndex],
                            leadingActions: leadingId == null
                                ? null
                                : buildActions(leadingId),
                          ),
                          if (showRepair && sourceIndex == rows.length - 1)
                            Align(
                              alignment: Alignment.centerLeft,
                              child: OutlinedButton.icon(
                                key: const Key('repair-conversation-shortcut'),
                                onPressed: onRepair,
                                icon: const Icon(
                                  Icons.healing_outlined,
                                  size: 18,
                                ),
                                label: const Text('修复对话'),
                              ),
                            ),
                          if (turnId != null && !isOutgoing(sourceIndex + 1))
                            Align(
                              alignment: Alignment.centerLeft,
                              child: buildActions(turnId),
                            ),
                        ],
                      )
                    : trailingItems[sourceIndex - rows.length],
              );
            },
            childCount: itemCount,
            findChildIndexCallback: (key) {
              final source = sourceIndexByRowKey[key];
              if (source != null) return itemCount - source - 1;
              final tail = trailingItems.indexWhere((item) => item.key == key);
              return tail < 0 ? null : trailingItems.length - tail - 1;
            },
          ),
        ),
      );
    }

    Widget buildList(bool refreshVisible) => Scrollbar(
      key: const Key('transcript-scrollbar'),
      controller: controller,
      thumbVisibility: false,
      trackVisibility: false,
      interactive: true,
      thickness: 4,
      radius: const Radius.circular(2),
      child: CustomScrollView(
        key: paginationViewportKey,
        center: _transcriptCenterSliverKey,
        anchor: 1,
        controller: controller,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        physics: editing
            ? const _EditingPhysics(parent: AlwaysScrollableScrollPhysics())
            : const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
        slivers: [
          buildItemsSliver(),
          SliverToBoxAdapter(child: SizedBox(height: bottomGap)),
          const SliverToBoxAdapter(
            key: _transcriptCenterSliverKey,
            child: SizedBox.shrink(),
          ),
        ],
      ),
    );
    return Stack(
      children: [
        if (rows.isEmpty && !state.loading && !showTiming)
          const Center(child: Text('暂无消息')),
        Positioned.fill(
          child: IgnorePointer(
            ignoring: initialBottomPending,
            child: Opacity(
              opacity: initialBottomPending ? 0 : 1,
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  onScrollNotification(notification);
                  return false;
                },
                child: _LegacyOlderHistoryRefresh(
                  controller: controller,
                  atStart: !state.loading && state.olderTurnsCursor == null,
                  onRefresh: onRefresh,
                  onRefreshStart: onRefreshStart,
                  refreshing: state.olderTurnsLoading,
                  builder: (context, refreshVisible) =>
                      buildList(refreshVisible),
                ),
              ),
            ),
          ),
        ),
        if (state.loading)
          const Center(
            child: SizedBox.square(
              dimension: 28,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
        if (showJumpToBottom)
          Positioned(
            left: 0,
            right: 0,
            bottom: 16,
            child: Material(
              color: _workRaised,
              shape: const CircleBorder(side: BorderSide(color: _workBorder)),
              elevation: 3,
              child: IconButton(
                tooltip: '回到底部',
                onPressed: onJumpToBottom,
                icon: const Icon(Icons.arrow_downward_rounded),
              ),
            ),
          ),
      ],
    );
  }
}

const _olderHistoryTriggerExtent = 82.0;
const _transcriptCenterSliverKey = ValueKey<String>('transcript-center-sliver');
const _transcriptBottomOffset = 0.0;
const _olderHistoryIndicatorExtent = 54.0;
const _olderHistoryLoadingExtent = 108.0;
const _transcriptVerticalPadding = 10.0;
const _olderHistoryRetractDuration = Duration(milliseconds: 220);

typedef _OlderHistoryBuilder =
    Widget Function(BuildContext context, bool refreshVisible);

class _LegacyOlderHistoryRefresh extends StatefulWidget {
  const _LegacyOlderHistoryRefresh({
    required this.controller,
    required this.atStart,
    required this.onRefresh,
    required this.onRefreshStart,
    required this.refreshing,
    required this.builder,
  });

  final ScrollController controller;
  final bool atStart;
  final Future<void> Function()? onRefresh;
  final VoidCallback onRefreshStart;
  final bool refreshing;
  final _OlderHistoryBuilder builder;

  @override
  State<_LegacyOlderHistoryRefresh> createState() =>
      _LegacyOlderHistoryRefreshState();
}

class _LegacyOlderHistoryRefreshState
    extends State<_LegacyOlderHistoryRefresh> {
  int? _pointer;
  double? _pointerStartDy;
  double? _pointerCurrentDy;
  Duration? _pointerDownTime;
  double _pointerDistanceToStart = 0;
  bool _pointerIsScrollGesture = false;
  double _pulledExtent = 0;
  bool _armed = false;
  bool _refreshing = false;
  bool _retracting = false;

  bool get _refreshVisible => _refreshing || widget.refreshing;

  void _handlePointerDown(PointerDownEvent event) {
    if (_pointer == null && !_refreshVisible && !_retracting) {
      _pointer = event.pointer;
      _pointerStartDy = event.position.dy;
      _pointerCurrentDy = event.position.dy;
      _pointerDownTime = event.timeStamp;
      _pointerIsScrollGesture = false;
      final position = widget.controller.hasClients
          ? widget.controller.position
          : null;
      _pointerDistanceToStart = position == null
          ? 0
          : (position.pixels - position.minScrollExtent)
                .clamp(0.0, double.infinity)
                .toDouble();
    }
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (_pointer != event.pointer) return;
    _pointerCurrentDy = event.position.dy;
    final startDy = _pointerStartDy;
    final downTime = _pointerDownTime;
    if (startDy == null || downTime == null) return;
    final delta = event.position.dy - startDy;
    if (!_pointerIsScrollGesture &&
        delta.abs() >= 18 &&
        event.timeStamp - downTime < const Duration(milliseconds: 500)) {
      _pointerIsScrollGesture = true;
    }
    if (!_pointerIsScrollGesture) return;
    _updatePullExtent(
      (delta - _pointerDistanceToStart).clamp(0.0, double.infinity).toDouble(),
    );
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (_pointer != event.pointer) return;
    _pointer = null;
    _pointerStartDy = null;
    _pointerCurrentDy = null;
    _pointerDownTime = null;
    _pointerIsScrollGesture = false;
    final refresh = widget.onRefresh;
    if (_armed && refresh != null) {
      widget.onRefreshStart();
      setState(() {
        _refreshing = true;
        _pulledExtent = 0;
        _armed = false;
      });
      unawaited(_runRefresh(refresh));
    } else {
      _resetPull();
    }
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (_pointer != event.pointer) return;
    _pointer = null;
    _pointerStartDy = null;
    _pointerCurrentDy = null;
    _pointerDownTime = null;
    _pointerIsScrollGesture = false;
    _resetPull();
  }

  bool _handleScroll(ScrollNotification notification) {
    if (notification.depth != 0 ||
        _pointer == null ||
        _refreshVisible ||
        _retracting) {
      return false;
    }
    final scrollExtent =
        (notification.metrics.minScrollExtent - notification.metrics.pixels)
            .clamp(0.0, double.infinity)
            .toDouble();
    final pointerExtent =
        ((_pointerCurrentDy ?? 0) -
                (_pointerStartDy ?? 0) -
                _pointerDistanceToStart)
            .clamp(0.0, double.infinity)
            .toDouble();
    final extent = _pointerIsScrollGesture
        ? scrollExtent > pointerExtent
              ? scrollExtent
              : pointerExtent
        : scrollExtent;
    _updatePullExtent(extent);
    return false;
  }

  void _updatePullExtent(double extent) {
    final armed = extent >= _olderHistoryTriggerExtent;
    if ((extent - _pulledExtent).abs() < 0.5 && armed == _armed) return;
    setState(() {
      _pulledExtent = extent;
      _armed = armed;
    });
  }

  void _resetPull() {
    if (!mounted || (_pulledExtent == 0 && !_armed)) return;
    setState(() {
      _pulledExtent = 0;
      _armed = false;
    });
  }

  Future<void> _runRefresh(Future<void> Function() refresh) async {
    try {
      // Let the loading sliver reserve the same header space as the legacy
      // Compose screen before pagination captures the current scroll extent.
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      await refresh();
    } finally {
      if (mounted) {
        setState(() {
          _refreshing = false;
          _retracting = true;
        });
        await Future<void>.delayed(_olderHistoryRetractDuration);
        if (mounted) {
          setState(() => _retracting = false);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final refreshVisible = _refreshVisible;
    final indicatorHeight = _pulledExtent
        .clamp(0.0, _olderHistoryIndicatorExtent)
        .toDouble();
    return Listener(
      onPointerDown: _handlePointerDown,
      onPointerMove: _handlePointerMove,
      onPointerUp: _handlePointerUp,
      onPointerCancel: _handlePointerCancel,
      child: Stack(
        children: [
          Positioned.fill(
            child: AbsorbPointer(
              absorbing: refreshVisible,
              child: NotificationListener<ScrollNotification>(
                onNotification: _handleScroll,
                child: widget.builder(context, refreshVisible),
              ),
            ),
          ),
          if (!refreshVisible &&
              indicatorHeight > 0 &&
              (widget.onRefresh != null || widget.atStart))
            Positioned(
              left: 0,
              right: 0,
              top: _pulledExtent - indicatorHeight,
              height: indicatorHeight,
              child: IgnorePointer(
                child: ClipRect(
                  child: widget.atStart
                      ? Center(
                          child: Text(
                            '暂无更早消息',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        )
                      : _OlderHistoryIndicator(loading: false, armed: _armed),
                ),
              ),
            ),
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            child: IgnorePointer(
              child: _OlderHistoryLoadingHeader(visible: refreshVisible),
            ),
          ),
        ],
      ),
    );
  }
}

class _OlderHistoryLoadingHeader extends StatefulWidget {
  const _OlderHistoryLoadingHeader({required this.visible});

  final bool visible;

  @override
  State<_OlderHistoryLoadingHeader> createState() =>
      _OlderHistoryLoadingHeaderState();
}

class _OlderHistoryLoadingHeaderState extends State<_OlderHistoryLoadingHeader>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _olderHistoryRetractDuration,
    value: widget.visible ? 1 : 0,
  );
  late final Animation<double> _heightFactor = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
  );

  @override
  void didUpdateWidget(_OlderHistoryLoadingHeader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible == oldWidget.visible) return;
    if (widget.visible) {
      _controller.value = 1;
    } else {
      _controller.reverse();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final heightFactor = _heightFactor.value;
        if (!widget.visible && _controller.isDismissed) {
          return const SizedBox.shrink();
        }
        return ClipRect(
          child: Align(
            alignment: Alignment.topCenter,
            heightFactor: heightFactor,
            child: child,
          ),
        );
      },
      child: const ColoredBox(
        color: _workSurface,
        child: SizedBox(
          height: _olderHistoryLoadingExtent,
          child: _OlderHistoryIndicator(loading: true, armed: true),
        ),
      ),
    );
  }
}

class _SubAgentActivityGroupBlock extends StatelessWidget {
  const _SubAgentActivityGroupBlock({
    required this.entries,
    required this.enabled,
    required this.onOpenSubAgent,
  });

  final List<TimelineEntry> entries;
  final bool enabled;
  final void Function(String threadId, String agentName) onOpenSubAgent;

  @override
  Widget build(BuildContext context) {
    final agents = entries.toSubAgentActivityPresentations();
    if (agents.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final agent in agents)
          KeyedSubtree(
            key: ValueKey(
              'sub-agent-activity:${entries[agent.timelineIndex].id}:${agent.timelineIndex}',
            ),
            child: _SubAgentActivityRow(
              agent: agent,
              enabled: enabled,
              onOpenSubAgent: onOpenSubAgent,
            ),
          ),
      ],
    );
  }
}

class _SubAgentActivityRow extends StatelessWidget {
  const _SubAgentActivityRow({
    required this.agent,
    required this.enabled,
    required this.onOpenSubAgent,
  });

  final SubAgentPresentation agent;
  final bool enabled;
  final void Function(String threadId, String agentName) onOpenSubAgent;

  @override
  Widget build(BuildContext context) {
    final canOpen = enabled && agent.isOpenable;
    return Semantics(
      button: canOpen,
      label: agent.isParentMessage
          ? agent.activityLabel
          : agent.isMessageActivity
          ? '已向 ${agent.name} 发送消息'
          : '${agent.name} ${agent.activityLabel}',
      child: Tooltip(
        message: agent.path.isEmpty ? agent.name : agent.path,
        child: InkWell(
          key: agent.isConfirmed
              ? ValueKey('sub-agent-chip:${agent.threadId}')
              : null,
          onTap: canOpen
              ? () => onOpenSubAgent(agent.threadId, agent.name)
              : null,
          borderRadius: BorderRadius.circular(4),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 36),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: DefaultTextStyle(
                style: Theme.of(
                  context,
                ).textTheme.bodyMedium!.copyWith(color: codexMuted),
                child: Row(
                  children: [
                    if (agent.isMessageActivity)
                      const Icon(
                        Icons.chat_bubble_outline,
                        size: 18,
                        color: codexMuted,
                      )
                    else
                      _SubAgentAvatar(identity: agent.avatarIdentityKey),
                    const SizedBox(width: 7),
                    if (agent.isMessageActivity && !agent.isParentMessage)
                      const Text('已向 '),
                    if (!agent.isParentMessage)
                      Flexible(
                        child: Text(
                          agent.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    if (!agent.isParentMessage) const SizedBox(width: 4),
                    if (agent.isParentMessage)
                      Flexible(
                        child: Text(
                          agent.activityLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      )
                    else
                      Text(agent.activityLabel, maxLines: 1),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SubAgentAvatar extends StatelessWidget {
  const _SubAgentAvatar({required this.identity});

  final String identity;

  static const _palette = <Color>[
    Color(0xFF71A7F7),
    Color(0xFF9A8CFF),
    Color(0xFF51C7C7),
    Color(0xFFE38CC4),
    Color(0xFFE5A65E),
    Color(0xFF78C98A),
    Color(0xFFA78BFA),
  ];

  @override
  Widget build(BuildContext context) {
    final color = _palette[subAgentAvatarColorIndex(identity, _palette.length)];
    return Icon(
      Icons.hub_rounded,
      key: ValueKey('sub-agent-icon:$identity'),
      size: 18,
      color: color,
    );
  }
}

class _SubAgentPageTitle extends StatelessWidget {
  const _SubAgentPageTitle({required this.threadId, required this.name});

  final String threadId;
  final String name;

  @override
  Widget build(BuildContext context) {
    final leaf = name
        .trim()
        .replaceFirst(RegExp(r'[\\/]+$'), '')
        .split(RegExp(r'[\\/]'))
        .last;
    return Row(
      key: const Key('sub-agent-page-title'),
      children: [
        _SubAgentAvatar(identity: threadId),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            leaf.isNotEmpty ? leaf : '智能体',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}

class _OlderHistoryIndicator extends StatelessWidget {
  const _OlderHistoryIndicator({required this.loading, required this.armed});

  final bool loading;
  final bool armed;

  @override
  Widget build(BuildContext context) {
    final label = loading
        ? '正在加载更多...'
        : armed
        ? '松开加载更多'
        : '下拉加载更多';
    return Center(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (loading)
            const SizedBox.square(
              dimension: 17,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          else
            Icon(
              armed ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
              size: 21,
              color: codexMuted,
            ),
          const SizedBox(width: 7),
          Text(label, style: Theme.of(context).textTheme.bodySmall),
        ],
      ),
    );
  }
}

/// One incoming stroke splitting into two outward arrows, as in native Codex.
class _TurnForkIcon extends StatelessWidget {
  const _TurnForkIcon();

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: const Size.square(_turnActionIconSize),
    painter: _TurnForkGlyph(IconTheme.of(context).color ?? codexMuted),
  );
}

class _TurnForkGlyph extends CustomPainter {
  const _TurnForkGlyph(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.65
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.save();
    canvas.scale(size.width / 20, size.height / 20);
    final path = Path()
      ..moveTo(2, 10)
      ..lineTo(5, 10)
      ..quadraticBezierTo(8, 10, 10, 8)
      ..lineTo(17, 2.5)
      ..moveTo(12.5, 2.5)
      ..lineTo(17, 2.5)
      ..lineTo(17, 7)
      ..moveTo(6.5, 10)
      ..quadraticBezierTo(8, 10, 10, 12)
      ..lineTo(17, 17.5)
      ..moveTo(12.5, 17.5)
      ..lineTo(17, 17.5)
      ..lineTo(17, 13);
    canvas.drawPath(path, stroke);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_TurnForkGlyph oldDelegate) => oldDelegate.color != color;
}

class _TimelineCard extends StatelessWidget {
  const _TimelineCard({
    required this.entry,
    required this.onOpenImage,
    required this.imageLoadingPath,
    required this.onOpenRemoteFile,
    required this.onOpenDiff,
    required this.canReview,
    required this.canRollback,
    required this.onReview,
    required this.onRollback,
    required this.onTextSelectionChanged,
  });

  final TimelineEntry entry;
  final _OpenRemoteImage onOpenImage;
  final String? imageLoadingPath;
  final Future<void> Function(String path) onOpenRemoteFile;
  final ValueChanged<FileChange> onOpenDiff;
  final bool canReview;
  final bool canRollback;
  final Future<void> Function() onReview;
  final Future<void> Function() onRollback;
  final VoidCallback onTextSelectionChanged;

  @override
  Widget build(BuildContext context) {
    if (entry.detailsItemId.isNotEmpty &&
        entry.kind == TimelineKind.agentMessage) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (entry.text.isNotEmpty) Text(entry.text),
          _HistoryDetailsLoader(entry: entry, automatic: false),
        ],
      );
    }
    if (entry.kind == TimelineKind.agentMessage) {
      if (entry.questions.isNotEmpty) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _MarkdownMessage(
              entry.text.trim().isNotEmpty
                  ? entry.text
                  : entry.questions.map((q) => q.question).join('\n\n'),
              onOpenRemoteFile: onOpenRemoteFile,
              onOpenRemoteImage: onOpenImage,
              onSelectionChanged: onTextSelectionChanged,
            ),
            const SizedBox(height: 6),
            AsyncQuestionButton(entry: entry),
          ],
        );
      }
      return _MarkdownMessage(
        entry.text,
        onOpenRemoteFile: onOpenRemoteFile,
        onOpenRemoteImage: onOpenImage,
        onSelectionChanged: onTextSelectionChanged,
      );
    }
    if (entry.kind == TimelineKind.reasoning ||
        entry.kind == TimelineKind.plan) {
      return _CollapsibleTimelineRow(
        entry: entry,
        onTextSelectionChanged: onTextSelectionChanged,
      );
    }
    final imagePath = imagePreviewPath(entry);
    if (imagePath != null) {
      return _ImageTimelineCard(
        entry: entry,
        path: imagePath,
        loading: imagePath == imageLoadingPath,
        onOpenImage: onOpenImage,
        onTextSelectionChanged: onTextSelectionChanged,
      );
    }
    return switch (entry.kind) {
      TimelineKind.fileChange => _FileChangeTimelineCard(
        entry: entry,
        onOpenDiff: onOpenDiff,
        canReview: canReview,
        canRollback: canRollback,
        onReview: onReview,
        onRollback: onRollback,
      ),
      TimelineKind.tool => _ToolTimelineCard(
        entry: entry,
        onTextSelectionChanged: onTextSelectionChanged,
      ),
      TimelineKind.review => _ReviewTimelineCard(
        entry: entry,
        onOpenRemoteImage: onOpenImage,
        onOpenRemoteFile: onOpenRemoteFile,
        onTextSelectionChanged: onTextSelectionChanged,
      ),
      TimelineKind.notice || TimelineKind.subAgent => Text(
        entry.text.trim().isEmpty ? entry.title : entry.text,
        style: Theme.of(
          context,
        ).textTheme.bodySmall?.copyWith(color: codexMuted),
      ),
      _ => const SizedBox.shrink(),
    };
  }
}

class _UserMessageTimelineCard extends StatelessWidget {
  const _UserMessageTimelineCard({
    required this.entry,
    required this.leadingActions,
    required this.attachments,
    required this.onEdit,
    required this.onCopy,
    required this.onTextSelectionChanged,
  });

  final TimelineEntry entry;
  final Widget? leadingActions;
  final Widget? attachments;
  final VoidCallback? onEdit;
  final VoidCallback? onCopy;
  final VoidCallback onTextSelectionChanged;

  @override
  Widget build(BuildContext context) {
    final bubble = Material(
      key: Key('user-message-card-${entry.id}'),
      color: const Color(0xFF2B3730),
      shape: RoundedRectangleBorder(
        side: const BorderSide(color: Color(0xFF53735D)),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (entry.text.isNotEmpty)
              _SelectablePlainText(
                entry.text,
                onSelectionChanged: onTextSelectionChanged,
              ),
            if (entry.detailsItemId.isNotEmpty)
              _HistoryDetailsLoader(entry: entry, automatic: false),
            if (attachments != null) ...[
              if (entry.text.isNotEmpty) const SizedBox(height: 8),
              attachments!,
            ],
          ],
        ),
      ),
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (leadingActions != null) ...[
          leadingActions!,
          const SizedBox(width: 6),
        ],
        Expanded(
          child: Align(
            alignment: Alignment.centerRight,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                if (leadingActions != null)
                  bubble
                else
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: MediaQuery.sizeOf(context).width * 0.80,
                    ),
                    child: bubble,
                  ),
                if (onEdit != null || onCopy != null)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (onCopy != null)
                        IconButton(
                          key: Key('copy-user-message-${entry.id}'),
                          tooltip: '复制消息',
                          color: codexMuted,
                          style: _turnActionStyle,
                          onPressed: onCopy,
                          icon: const Icon(
                            Icons.copy_outlined,
                            size: _turnActionIconSize,
                          ),
                        ),
                      if (onEdit != null)
                        IconButton(
                          key: Key('edit-user-message-${entry.id}'),
                          tooltip: '编辑消息',
                          color: codexMuted,
                          style: _turnActionStyle,
                          onPressed: onEdit,
                          icon: const Icon(
                            Icons.edit_outlined,
                            size: _turnActionIconSize,
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

// Flutter's implicit reveal computes the wrong offset for a field in the
// reverse sliver above our center. While editing, position the complete editor
// from its painted bounds instead. Manual scrolling and text scrolling remain.
class _EditingPhysics extends BouncingScrollPhysics {
  const _EditingPhysics({super.parent});

  @override
  bool get allowImplicitScrolling => false;

  @override
  _EditingPhysics applyTo(ScrollPhysics? ancestor) =>
      _EditingPhysics(parent: buildParent(ancestor));
}

class _HistoryMessageEditor extends StatefulWidget {
  const _HistoryMessageEditor({
    required this.entry,
    required this.canSend,
    required this.attachments,
    required this.onCancel,
    required this.onSend,
  });

  final TimelineEntry entry;
  final bool canSend;
  final Widget? attachments;
  final VoidCallback onCancel;
  final Future<bool> Function(String text) onSend;

  @override
  State<_HistoryMessageEditor> createState() => _HistoryMessageEditorState();
}

class _HistoryMessageEditorState extends State<_HistoryMessageEditor>
    with AutomaticKeepAliveClientMixin {
  late final _text = TextEditingController(text: widget.entry.text);
  final _focus = FocusNode();
  bool _sending = false;
  bool _failed = false;
  double? _lastInset;

  @override
  bool get wantKeepAlive => true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    if (_lastInset == null || (inset > (_lastInset ?? 0) && _focus.hasFocus)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          final box = context.findRenderObject() as RenderBox;
          final scrollable = Scrollable.of(context);
          final viewport = scrollable.context.findRenderObject() as RenderBox;
          final top = box.localToGlobal(Offset.zero, ancestor: viewport).dy;
          final space = viewport.size.height - box.size.height;
          if (!top.isFinite || (top >= 0 && top <= space)) return;
          final position = scrollable.position;
          final target = position.pixels + top - (space > 0 ? space * 0.35 : 0);
          position.jumpTo(
            target.clamp(position.minScrollExtent, position.maxScrollExtent),
          );
        }
      });
    }
    _lastInset = inset;
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_sending || !widget.canSend || _text.text.trim().isEmpty) return;
    _focus.unfocus();
    setState(() {
      _sending = true;
      _failed = false;
    });
    bool accepted;
    try {
      accepted = await widget.onSend(_text.text);
    } on Exception {
      accepted = false;
    }
    if (mounted) {
      setState(() {
        _sending = false;
        _failed = !accepted;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final id = widget.entry.id;
    return Material(
      color: _workPopupSurface,
      borderRadius: BorderRadius.circular(16),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 12, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: Key('edit-user-message-input-$id'),
              controller: _text,
              focusNode: _focus,
              autofocus: true,
              readOnly: _sending,
              minLines: 2,
              maxLines: 5,
              textInputAction: TextInputAction.newline,
              decoration: const InputDecoration(
                hintText: '编辑消息',
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                isDense: true,
                contentPadding: EdgeInsets.zero,
              ),
            ),
            if (widget.attachments != null) ...[
              const SizedBox(height: 8),
              widget.attachments!,
            ],
            const SizedBox(height: 8),
            Text(
              '发送后会清除这条消息之后的对话，不会还原文件。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (_failed)
              const Text('发送未完成，可重试或取消', style: TextStyle(color: codexRed)),
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 6,
                children: [
                  OutlinedButton(
                    key: Key('edit-user-message-cancel-$id'),
                    onPressed: _sending ? null : widget.onCancel,
                    style: OutlinedButton.styleFrom(foregroundColor: codexText),
                    child: const Text('取消'),
                  ),
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _text,
                    builder: (context, value, _) => FilledButton(
                      key: Key('edit-user-message-send-$id'),
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFF097BCC),
                        foregroundColor: Colors.white,
                      ),
                      onPressed:
                          _sending ||
                              !widget.canSend ||
                              value.text.trim().isEmpty
                          ? null
                          : _submit,
                      child: _sending
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('发送'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FileChangeTimelineCard extends StatefulWidget {
  const _FileChangeTimelineCard({
    required this.entry,
    required this.onOpenDiff,
    required this.canReview,
    required this.canRollback,
    required this.onReview,
    required this.onRollback,
  });

  final TimelineEntry entry;
  final ValueChanged<FileChange> onOpenDiff;
  final bool canReview;
  final bool canRollback;
  final Future<void> Function() onReview;
  final Future<void> Function() onRollback;

  @override
  State<_FileChangeTimelineCard> createState() =>
      _FileChangeTimelineCardState();
}

class _FileChangeTimelineCardState extends State<_FileChangeTimelineCard> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final editStatus = _terminalCommandStatus(entry.status);
    final turnStatus = _terminalCommandStatus(entry.turnStatus);
    final editing =
        editStatus?.label == '运行中' &&
        (turnStatus == null || turnStatus.label == '运行中');
    final fileCount = entry.changes.length;
    final deferred = entry.detailsItemId.isNotEmpty;
    final summary = editing
        ? '正在编辑文件'
        : editStatus?.color == codexRed
        ? '编辑文件 · ${editStatus!.label}'
        : deferred
        ? (entry.title.isNotEmpty ? entry.title : '已编辑文件')
        : '已编辑 $fileCount 个文件';
    final title = Text(
      summary,
      style: Theme.of(
        context,
      ).textTheme.labelLarge?.copyWith(color: codexMuted),
    );
    final additions = entry.changes.fold<int>(
      0,
      (total, change) => total + change.additions,
    );
    final deletions = entry.changes.fold<int>(
      0,
      (total, change) => total + change.deletions,
    );
    final visibleChanges = _expanded
        ? entry.changes
        : entry.changes.take(3).toList(growable: false);
    final hiddenCount = entry.changes.length - visibleChanges.length;
    final shape = RoundedRectangleBorder(
      side: const BorderSide(color: _workBorder),
      borderRadius: BorderRadius.circular(8),
    );
    return Material(
      color: const Color(0xFF1B1B1B),
      shape: shape,
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Row(
              children: [
                const Icon(Icons.edit_outlined, size: 17, color: codexMuted),
                const SizedBox(width: 6),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      editing ? _WorkStatusShimmer(child: title) : title,
                      if (entry.changes.isNotEmpty)
                        Row(
                          children: [
                            Text(
                              '+$additions',
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: _workGreen),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '-$deletions',
                              style: Theme.of(
                                context,
                              ).textTheme.bodySmall?.copyWith(color: codexRed),
                            ),
                          ],
                        ),
                    ],
                  ),
                ),
                if (widget.canRollback)
                  SizedBox.square(
                    dimension: 36,
                    child: IconButton(
                      tooltip: '撤销上一轮会话',
                      padding: EdgeInsets.zero,
                      onPressed: () => unawaited(widget.onRollback()),
                      icon: const Icon(Icons.undo, size: 19),
                    ),
                  ),
                if (widget.canReview) ...[
                  const SizedBox(width: 4),
                  SizedBox(
                    height: 36,
                    child: OutlinedButton(
                      onPressed: () => unawaited(widget.onReview()),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: codexText,
                        side: const BorderSide(color: _workBorder),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(7),
                        ),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      child: Text(
                        '审核',
                        style: Theme.of(context).textTheme.labelLarge,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (deferred) _HistoryDetailsLoader(entry: entry, automatic: false),
          for (final change in visibleChanges) ...[
            const Divider(height: 1, color: _workBorder),
            InkWell(
              onTap: () => widget.onOpenDiff(change),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 9,
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.edit_outlined,
                      size: 14,
                      color: codexMuted,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        change.path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          color: codexMuted,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '+${change.additions}',
                      style: Theme.of(
                        context,
                      ).textTheme.bodySmall?.copyWith(color: _workGreen),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      '-${change.deletions}',
                      style: Theme.of(
                        context,
                      ).textTheme.bodySmall?.copyWith(color: codexRed),
                    ),
                  ],
                ),
              ),
            ),
          ],
          if (entry.changes.length > 3) ...[
            const Divider(height: 1, color: _workBorder),
            InkWell(
              onTap: () => setState(() => _expanded = !_expanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 9,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        _expanded ? '收起文件' : '再显示 $hiddenCount 个文件',
                        style: Theme.of(
                          context,
                        ).textTheme.bodyMedium?.copyWith(color: codexMuted),
                      ),
                    ),
                    Icon(
                      _expanded
                          ? Icons.keyboard_arrow_up
                          : Icons.keyboard_arrow_down,
                      size: 19,
                      color: codexMuted,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _AggregateDiffTimelineCard extends StatelessWidget {
  const _AggregateDiffTimelineCard({
    super.key,
    required this.change,
    required this.onOpen,
  });

  final FileChange change;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) => Material(
    color: _workRaised,
    shape: RoundedRectangleBorder(
      side: const BorderSide(color: _workBorder),
      borderRadius: BorderRadius.circular(6),
    ),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onOpen,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
        child: Row(
          children: [
            const Icon(Icons.code, size: 18),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '工作区差异',
                    style: TextStyle(fontWeight: FontWeight.w500),
                  ),
                  Row(
                    children: [
                      Text(
                        '+${change.additions}',
                        style: Theme.of(
                          context,
                        ).textTheme.bodySmall?.copyWith(color: _workGreen),
                      ),
                      const SizedBox(width: 7),
                      Text(
                        '-${change.deletions}',
                        style: Theme.of(
                          context,
                        ).textTheme.bodySmall?.copyWith(color: codexRed),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            TextButton(onPressed: onOpen, child: const Text('查看差异')),
          ],
        ),
      ),
    ),
  );
}

class _ToolTimelineCard extends StatefulWidget {
  const _ToolTimelineCard({
    required this.entry,
    required this.onTextSelectionChanged,
  });

  final TimelineEntry entry;
  final VoidCallback onTextSelectionChanged;

  @override
  State<_ToolTimelineCard> createState() => _ToolTimelineCardState();
}

class _ToolTimelineCardState extends State<_ToolTimelineCard> {
  bool _expanded = false;

  @override
  void didUpdateWidget(covariant _ToolTimelineCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.id != widget.entry.id ||
        oldWidget.entry.turnId != widget.entry.turnId) {
      _expanded = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final status = _commandStatus(entry.status);
    final icon = entry.toolServer.trim().isEmpty
        ? const Icon(Icons.code, size: 17)
        : const IconTheme(
            data: IconThemeData(color: codexMuted),
            child: _McpIntegrationMark(size: 17),
          );
    return Material(
      key: ValueKey('tool-card-${entry.id}'),
      color: _workRaised,
      shape: RoundedRectangleBorder(
        side: const BorderSide(color: _workBorder),
        borderRadius: BorderRadius.circular(6),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Tooltip(
            message: _expanded ? '收起工具详情' : '展开工具详情',
            child: InkWell(
              onTap: () => setState(() => _expanded = !_expanded),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 9,
                ),
                child: Row(
                  children: [
                    icon,
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        entry.title.trim().isEmpty ? '工具' : entry.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelLarge,
                      ),
                    ),
                    if (status != null)
                      Text(
                        status.label,
                        style: Theme.of(
                          context,
                        ).textTheme.bodySmall?.copyWith(color: status.color),
                      ),
                    const SizedBox(width: 4),
                    AnimatedRotation(
                      key: const Key('tool-expand-arrow'),
                      turns: _expanded ? 0.5 : 0,
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      child: const Icon(Icons.keyboard_arrow_down, size: 18),
                    ),
                  ],
                ),
              ),
            ),
          ),
          AnimatedSize(
            key: const Key('tool-details-animation'),
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: _expanded
                ? Padding(
                    padding: const EdgeInsets.fromLTRB(11, 0, 11, 10),
                    child: entry.detailsItemId.isNotEmpty
                        ? _HistoryDetailsLoader(entry: entry)
                        : entry.text.trim().isEmpty
                        ? const Text(
                            '暂无工具详情',
                            style: TextStyle(color: codexMuted),
                          )
                        : _BoundedSelectableText(
                            entry.text,
                            onSelectionChanged: widget.onTextSelectionChanged,
                          ),
                  )
                : const SizedBox(width: double.infinity),
          ),
        ],
      ),
    );
  }
}

class _ReviewTimelineCard extends StatelessWidget {
  const _ReviewTimelineCard({
    required this.entry,
    required this.onOpenRemoteImage,
    required this.onOpenRemoteFile,
    required this.onTextSelectionChanged,
  });

  final TimelineEntry entry;
  final _OpenRemoteImage onOpenRemoteImage;
  final Future<void> Function(String path) onOpenRemoteFile;
  final VoidCallback onTextSelectionChanged;

  @override
  Widget build(BuildContext context) => Material(
    color: _workRaised,
    borderRadius: BorderRadius.circular(6),
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.rate_review_outlined, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  entry.title,
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
              ),
            ],
          ),
          if (entry.text.trim().isNotEmpty) ...[
            const SizedBox(height: 8),
            _MarkdownMessage(
              entry.text,
              onOpenRemoteFile: onOpenRemoteFile,
              onOpenRemoteImage: onOpenRemoteImage,
              onSelectionChanged: onTextSelectionChanged,
            ),
          ],
        ],
      ),
    ),
  );
}

RequestUsageSummary _usageSummary(AppUiState state) => RequestUsageSummary(
  profileId: state.selectedProfileId ?? '',
  agent: state.activeAgent,
  provider: state.activeThread?.modelProvider ?? '',
  threadId: state.activeThread?.id ?? '',
  turnId: state.activeTurnId ?? state.turnTiming?.turnId ?? '',
);

class _TurnTimingFooter extends StatefulWidget {
  const _TurnTimingFooter({
    super.key,
    required this.state,
    required this.timing,
  });

  final AppUiState state;
  final TurnTiming? timing;
  bool get running => state.running;

  @override
  State<_TurnTimingFooter> createState() => _TurnTimingFooterState();
}

class _TurnTimingFooterState extends State<_TurnTimingFooter> {
  Timer? _timer;
  int _nowMillis = DateTime.now().millisecondsSinceEpoch;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant _TurnTimingFooter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.running != widget.running ||
        oldWidget.timing?.startedAtMillis != widget.timing?.startedAtMillis) {
      _syncTimer();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _syncTimer() {
    _timer?.cancel();
    _timer = null;
    _nowMillis = DateTime.now().millisecondsSinceEpoch;
    if (!widget.running) return;
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) {
        setState(() => _nowMillis = DateTime.now().millisecondsSinceEpoch);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final timing = widget.timing;
    if (widget.running) {
      final elapsed = timing == null
          ? null
          : _formatTurnElapsed(timing.startedAtMillis, _nowMillis);
      final persistent = _isPersistentTurn(widget.state);
      return Semantics(
        label: elapsed == null
            ? persistent
                  ? '持续模式，正在处理'
                  : '正在处理'
            : persistent
            ? '持续模式，正在处理，已运行 $elapsed'
            : '正在处理，已运行 $elapsed',
        child: LayoutBuilder(
          builder: (context, constraints) => Row(
            children: [
              const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: codexText,
                ),
              ),
              const SizedBox(width: 9),
              // Keep the status and elapsed time together; reserve only their
              // natural width instead of assigning 65% of the row to metrics.
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: constraints.maxWidth * 0.8,
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: _ProcessingStatusText(elapsed: elapsed),
                ),
              ),
              if (persistent) ...const [
                SizedBox(width: 4),
                Tooltip(message: '持续模式', child: _PersistentTurnIndicator()),
              ],
              const SizedBox(width: 8),
              Expanded(child: _usageSummary(widget.state)),
            ],
          ),
        ),
      );
    }
    final completedAt = timing?.completedAtMillis;
    if (timing == null || completedAt == null) {
      return const SizedBox.shrink();
    }
    final elapsed = _formatTurnElapsed(timing.startedAtMillis, completedAt);
    final stopped = timing.stopped;
    return Semantics(
      label: stopped
          ? '已停止，已处理 $elapsed'
          : '本次耗时 $elapsed，完成于 ${_formatTurnCompletionTime(completedAt)}',
      child: Row(
        children: [
          Icon(
            stopped ? Icons.stop : Icons.check_circle,
            size: 16,
            color: stopped ? _workAmber : _workGreen,
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              stopped
                  ? '已停止  $elapsed'
                  : '$elapsed  完成于 ${_formatTurnCompletionTime(completedAt)}',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: codexMuted),
            ),
          ),
        ],
      ),
    );
  }
}

class _ProcessingStatusText extends StatelessWidget {
  const _ProcessingStatusText({required this.elapsed});

  final String? elapsed;

  @override
  Widget build(BuildContext context) {
    final textStyle = Theme.of(context).textTheme.bodySmall;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _WorkStatusShimmer(child: Text('正在处理', style: textStyle)),
        if (elapsed case final value?) ...[
          const SizedBox(width: 6),
          Text(value, style: textStyle?.copyWith(color: _workShimmerBase)),
        ],
      ],
    );
  }
}

final _workShimmerBase = codexMuted.withValues(alpha: 0.64);

class _WorkStatusShimmer extends StatefulWidget {
  const _WorkStatusShimmer({required this.child});

  final Widget child;

  @override
  State<_WorkStatusShimmer> createState() => _WorkStatusShimmerState();
}

class _WorkStatusShimmerState extends State<_WorkStatusShimmer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 2),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return widget.child;
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) => ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (bounds) => LinearGradient(
          colors: [
            _workShimmerBase,
            Colors.white.withValues(alpha: 0.68),
            Colors.white.withValues(alpha: 0.92),
            Colors.white.withValues(alpha: 0.68),
            _workShimmerBase,
          ],
          stops: const [0, 0.34, 0.5, 0.66, 1],
          begin: Alignment(-3 + _controller.value * 6, 0),
          end: Alignment(-1 + _controller.value * 6, 0),
        ).createShader(bounds),
        child: child,
      ),
      child: widget.child,
    );
  }
}

String _formatTurnElapsed(int startedAtMillis, int endedAtMillis) {
  final normalizedStart =
      _normalizeEpochMillis(startedAtMillis) ?? endedAtMillis;
  final seconds = ((endedAtMillis - normalizedStart).clamp(0, 1 << 62)) ~/ 1000;
  final hours = seconds ~/ 3600;
  final minutes = (seconds % 3600) ~/ 60;
  final remainderSeconds = seconds % 60;
  if (hours > 0) return '${hours}h ${minutes}m ${remainderSeconds}s';
  if (minutes > 0) return '${minutes}m ${remainderSeconds}s';
  return '${remainderSeconds}s';
}

String _formatTurnCompletionTime(int completedAtMillis) {
  final normalized =
      _normalizeEpochMillis(completedAtMillis) ?? completedAtMillis;
  final value = DateTime.fromMillisecondsSinceEpoch(normalized).toLocal();
  String twoDigits(int number) => number.toString().padLeft(2, '0');
  return '${twoDigits(value.hour)}:${twoDigits(value.minute)}:'
      '${twoDigits(value.second)}';
}

int? _normalizeEpochMillis(int timestamp) {
  if (timestamp <= 0) return null;
  return timestamp < 100000000000 ? timestamp * 1000 : timestamp;
}

class _CollapsibleTimelineRow extends StatefulWidget {
  const _CollapsibleTimelineRow({
    required this.entry,
    required this.onTextSelectionChanged,
  });

  final TimelineEntry entry;
  final VoidCallback onTextSelectionChanged;

  @override
  State<_CollapsibleTimelineRow> createState() =>
      _CollapsibleTimelineRowState();
}

class _CollapsibleTimelineRowState extends State<_CollapsibleTimelineRow> {
  late bool _expanded = widget.entry.kind == TimelineKind.plan;

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final title = entry.title.trim().isEmpty ? '思考过程' : entry.title.trim();
    final text = entry.text.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: () => setState(() => _expanded = !_expanded),
          borderRadius: BorderRadius.circular(4),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Icon(
                  entry.kind == TimelineKind.plan
                      ? Icons.pending_outlined
                      : Icons.search,
                  size: 17,
                  color: codexMuted,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(
                      context,
                    ).textTheme.labelLarge?.copyWith(color: codexMuted),
                  ),
                ),
                Icon(
                  _expanded
                      ? Icons.keyboard_arrow_up
                      : Icons.keyboard_arrow_down,
                  size: 18,
                  color: codexMuted,
                ),
              ],
            ),
          ),
        ),
        if (_expanded && text.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 25, top: 4),
            child: _SelectablePlainText(
              text,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: codexMuted),
              onSelectionChanged: widget.onTextSelectionChanged,
            ),
          ),
      ],
    );
  }
}

class _HistoryDetailsLoader extends ConsumerStatefulWidget {
  const _HistoryDetailsLoader({required this.entry, this.automatic = true});
  final TimelineEntry entry;
  final bool automatic;

  @override
  ConsumerState<_HistoryDetailsLoader> createState() =>
      _HistoryDetailsLoaderState();
}

class _HistoryDetailsLoaderState extends ConsumerState<_HistoryDetailsLoader> {
  late bool _loading = widget.automatic;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.automatic) unawaited(Future<void>.microtask(_load));
  }

  Future<void> _load() async {
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await ref
          .read(appControllerProvider.notifier)
          .loadTimelineEntryDetails(widget.entry);
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = '详情读取失败，点击重试';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(12),
    child: _loading
        ? const Row(
            children: [
              SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              SizedBox(width: 10),
              Text('正在读取详情…'),
            ],
          )
        : TextButton(onPressed: _load, child: Text(_error ?? '读取完整内容')),
  );
}

class _ImageTimelineCard extends StatelessWidget {
  const _ImageTimelineCard({
    required this.entry,
    required this.path,
    required this.loading,
    required this.onOpenImage,
    required this.onTextSelectionChanged,
  });

  final TimelineEntry entry;
  final String path;
  final bool loading;
  final _OpenRemoteImage onOpenImage;
  final VoidCallback onTextSelectionChanged;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: _workRaised,
      borderRadius: BorderRadius.circular(6),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: loading ? null : () => onOpenImage(path),
        child: Padding(
          padding: const EdgeInsets.all(11),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.visibility, size: 17, color: codexText),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '查看了图片',
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                  ),
                  loading
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : SizedBox.square(
                          dimension: 30,
                          child: IconButton(
                            tooltip: '查看图片',
                            padding: EdgeInsets.zero,
                            onPressed: () => onOpenImage(path),
                            icon: const Icon(Icons.visibility, size: 18),
                          ),
                        ),
                ],
              ),
              const SizedBox(height: 7),
              _SelectablePlainText(
                path,
                maxLines: 1,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 12,
                  color: codexMuted,
                  letterSpacing: 0,
                ),
                onSelectionChanged: onTextSelectionChanged,
              ),
              if (entry.attachments.isNotEmpty) ...[
                const SizedBox(height: 7),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final attachment in entry.attachments)
                      _AttachmentChip(
                        attachment: attachment,
                        loading: false,
                        onOpenImage: onOpenImage,
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _CommandStatus {
  const _CommandStatus(this.label, this.color);

  final String label;
  final Color color;
}

_CommandStatus? _commandStatus(String raw) {
  return switch (raw.trim().toLowerCase()) {
    'completed' ||
    'complete' ||
    'done' => const _CommandStatus('完成', codexGreen),
    'failed' || 'error' || 'errored' => const _CommandStatus('失败', codexRed),
    'declined' || 'rejected' => const _CommandStatus('已拒绝', codexRed),
    'inprogress' ||
    'in_progress' ||
    'running' ||
    'active' => const _CommandStatus('运行中', codexAmber),
    _ => null,
  };
}

class _MarkdownMessage extends StatelessWidget {
  const _MarkdownMessage(
    this.text, {
    required this.onOpenRemoteFile,
    required this.onOpenRemoteImage,
    required this.onSelectionChanged,
  });

  final String text;
  final Future<void> Function(String path) onOpenRemoteFile;
  final _OpenRemoteImage onOpenRemoteImage;
  final VoidCallback onSelectionChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final base = MarkdownStyleSheet.fromTheme(theme);
    return SelectionArea(
      onSelectionChanged: (selection) {
        if (selection != null && selection.plainText.isNotEmpty) {
          onSelectionChanged();
        }
      },
      child: MarkdownBody(
        data: text,
        inlineSyntaxes: workMarkdownInlineSyntaxes,
        softLineBreak: true,
        styleSheet: base.copyWith(
          a: const TextStyle(
            color: _workLink,
            decoration: TextDecoration.underline,
            decorationColor: _workLink,
            letterSpacing: 0,
          ),
          p: theme.textTheme.bodyMedium?.copyWith(fontSize: 15, height: 1.2),
          code: theme.textTheme.bodySmall?.copyWith(
            fontFamily: 'monospace',
            color: codexText,
            // TextSpan backgrounds paint over SelectionArea's highlight. Keep
            // this transparent (also overrides Markdown's default code fill)
            // and paint the fenced block background in its decoration below.
            backgroundColor: Colors.transparent,
            letterSpacing: 0,
          ),
          codeblockPadding: const EdgeInsets.all(9),
          codeblockDecoration: BoxDecoration(
            color: codexBackground,
            border: Border.all(color: codexBorder),
            borderRadius: BorderRadius.circular(5),
          ),
          blockquotePadding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
          blockquoteDecoration: const BoxDecoration(
            border: Border(left: BorderSide(color: codexAmber, width: 3)),
          ),
          tableBorder: TableBorder.all(color: codexBorder),
        ),
        imageBuilder: (uri, title, alt) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.image_outlined, size: 17, color: codexMuted),
            const SizedBox(width: 5),
            Flexible(
              child: Text(
                alt?.trim().isNotEmpty == true ? alt! : uri.toString(),
              ),
            ),
          ],
        ),
        onTapLink: (_, href, _) {
          if (href == null) return;
          final remotePath = remoteFilePathFromLink(href);
          if (remotePath != null) {
            if (isPreviewableImagePath(remotePath)) {
              unawaited(onOpenRemoteImage(remotePath));
            } else {
              unawaited(onOpenRemoteFile(remotePath));
            }
          } else if (href.startsWith('sandbox:')) {
            _showTransientNotice(context, '不支持此沙箱链接：只能预览 /mnt/data/ 下的图片');
          } else {
            unawaited(_confirmAndOpenLink(context, href));
          }
        },
      ),
    );
  }
}

class _SelectablePlainText extends StatelessWidget {
  const _SelectablePlainText(
    this.text, {
    this.style,
    this.maxLines,
    this.onSelectionChanged,
  });

  final String text;
  final TextStyle? style;
  final int? maxLines;
  final VoidCallback? onSelectionChanged;

  @override
  Widget build(BuildContext context) => SelectionArea(
    onSelectionChanged: (selection) {
      if (selection != null && selection.plainText.isNotEmpty) {
        onSelectionChanged?.call();
      }
    },
    child: Text(text, style: style, maxLines: maxLines),
  );
}

class _BoundedSelectableText extends StatelessWidget {
  const _BoundedSelectableText(this.text, {this.onSelectionChanged});

  final String text;
  final VoidCallback? onSelectionChanged;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(maxHeight: 260),
    child: SingleChildScrollView(
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: _SelectablePlainText(
          text,
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 12,
            color: codexMuted,
            letterSpacing: 0,
          ),
          onSelectionChanged: onSelectionChanged,
        ),
      ),
    ),
  );
}

class _AttachmentChip extends StatelessWidget {
  const _AttachmentChip({
    required this.attachment,
    required this.loading,
    required this.onOpenImage,
  });

  final MessageAttachment attachment;
  final bool loading;
  final _OpenRemoteImage onOpenImage;

  @override
  Widget build(BuildContext context) {
    final image =
        attachment.mimeType.startsWith('image/') &&
        attachment.remotePath.startsWith('/');
    final displayName = attachment.name.trim().isEmpty
        ? image
              ? '图片'
              : '文件'
        : attachment.name;
    return Material(
      color: _workSurface,
      borderRadius: BorderRadius.circular(6),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: !image || loading
            ? null
            : () =>
                  onOpenImage(attachment.remotePath, fileName: attachment.name),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 260),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (loading)
                  const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  Icon(
                    image ? Icons.image_outlined : Icons.description_outlined,
                    size: 17,
                    color: image ? _workGreen : codexMuted,
                  ),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DiffScreen extends StatelessWidget {
  const _DiffScreen({required this.change});

  final FileChange change;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('文件差异'),
          Text(
            change.path,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
          ),
        ],
      ),
    ),
    body: SafeArea(top: false, child: _UnifiedDiffView(diff: change.diff)),
  );
}

enum _DiffLineKind { context, header, hunk, added, removed }

_DiffLineKind _diffLineKind(String line) {
  if (line.startsWith('@@')) return _DiffLineKind.hunk;
  if (line.startsWith('diff --git ') ||
      line.startsWith('index ') ||
      line.startsWith('--- ') ||
      line.startsWith('+++ ') ||
      line.startsWith('new file mode ') ||
      line.startsWith('deleted file mode ') ||
      line.startsWith('old mode ') ||
      line.startsWith('new mode ') ||
      line.startsWith('similarity index ') ||
      line.startsWith('rename from ') ||
      line.startsWith('rename to ') ||
      line.startsWith('Binary files ')) {
    return _DiffLineKind.header;
  }
  if (line.startsWith('+')) return _DiffLineKind.added;
  if (line.startsWith('-')) return _DiffLineKind.removed;
  return _DiffLineKind.context;
}

class _UnifiedDiffView extends StatelessWidget {
  const _UnifiedDiffView({required this.diff});

  final String diff;

  @override
  Widget build(BuildContext context) {
    if (diff.trim().isEmpty) {
      return const Center(child: Text('没有可显示的差异'));
    }
    final lines = diff.split('\n');
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: (constraints.maxWidth - 24).clamp(0, double.infinity),
            ),
            child: SelectionArea(
              child: IntrinsicWidth(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var index = 0; index < lines.length; index++)
                      _DiffLine(index: index, line: lines[index]),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DiffLine extends StatelessWidget {
  const _DiffLine({required this.index, required this.line});

  final int index;
  final String line;

  @override
  Widget build(BuildContext context) {
    final kind = _diffLineKind(line);
    final (foreground, background, semanticsLabel) = switch (kind) {
      _DiffLineKind.added => (
        const Color(0xFFB3E6BC),
        const Color(0xFF17351E),
        '新增行',
      ),
      _DiffLineKind.removed => (
        const Color(0xFFF4B1B5),
        const Color(0xFF3B1D20),
        '删除行',
      ),
      _DiffLineKind.hunk => (
        const Color(0xFFAFCBF1),
        const Color(0xFF1D3047),
        '差异区块',
      ),
      _DiffLineKind.header => (codexMuted, const Color(0xFF222222), '差异文件头'),
      _DiffLineKind.context => (codexText, Colors.transparent, '上下文行'),
    };
    return Semantics(
      label: semanticsLabel,
      container: true,
      child: Container(
        key: ValueKey('diff-line-${kind.name}-$index'),
        color: background,
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
        child: Text(
          line.isEmpty ? ' ' : line,
          softWrap: false,
          style: TextStyle(
            fontFamily: 'monospace',
            fontSize: 12,
            color: foreground,
            letterSpacing: 0,
            height: 1.35,
          ),
        ),
      ),
    );
  }
}

class _RemoteImageDialog extends StatefulWidget {
  const _RemoteImageDialog({
    required this.path,
    required this.fileName,
    required this.bytes,
    required this.onSave,
    this.canReload = true,
  });

  final bool canReload;
  final String path;
  final String? fileName;
  final Uint8List bytes;
  final Future<void> Function() onSave;

  @override
  State<_RemoteImageDialog> createState() => _RemoteImageDialogState();
}

class _RemoteImageLoadingOverlay extends StatelessWidget {
  const _RemoteImageLoadingOverlay({
    required this.path,
    required this.receivedBytes,
    required this.totalBytes,
  });

  final String path;
  final int receivedBytes;
  final int? totalBytes;

  @override
  Widget build(BuildContext context) {
    final total = totalBytes;
    final progress = total == null || total <= 0
        ? null
        : (receivedBytes / total).clamp(0.0, 1.0);
    final status = progress == null
        ? '正在加载图片…'
        : '正在加载图片 ${(progress * 100).round()}%';
    final details = total == null
        ? imageFileName(path)
        : '${_formatImageBytes(receivedBytes)} / ${_formatImageBytes(total)}';
    return Positioned.fill(
      child: Stack(
        alignment: Alignment.center,
        children: [
          const ModalBarrier(dismissible: false, color: Color(0x8A000000)),
          Semantics(
            liveRegion: true,
            label: status,
            value: details,
            child: Material(
              key: const Key('remote-image-loading-overlay'),
              color: _workRaised,
              borderRadius: BorderRadius.circular(7),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 220, maxWidth: 300),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 15, 16, 14),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(
                            Icons.image_outlined,
                            size: 19,
                            color: _workGreen,
                          ),
                          const SizedBox(width: 9),
                          Expanded(
                            child: Text(
                              status,
                              key: const Key('remote-image-loading-status'),
                              style: Theme.of(context).textTheme.labelLarge,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      LinearProgressIndicator(
                        key: const Key('remote-image-loading-progress'),
                        value: progress,
                        minHeight: 4,
                        borderRadius: BorderRadius.circular(2),
                        color: _workGreen,
                        backgroundColor: _workBorder,
                      ),
                      const SizedBox(height: 9),
                      Text(
                        details,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(
                          context,
                        ).textTheme.bodySmall?.copyWith(color: codexMuted),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _formatImageBytes(int bytes) {
  if (bytes >= 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '$bytes B';
}

class _RemoteImageDialogState extends State<_RemoteImageDialog> {
  bool _saving = false;

  @override
  Widget build(BuildContext context) => Dialog(
    backgroundColor: Colors.black,
    insetPadding: const EdgeInsets.all(10),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    clipBehavior: Clip.antiAlias,
    child: SizedBox(
      width: double.maxFinite,
      height: MediaQuery.sizeOf(context).height - 20,
      child: Column(
        children: [
          Row(
            children: [
              const SizedBox(width: 16),
              Expanded(
                child: Text(
                  widget.fileName?.trim().isNotEmpty == true
                      ? widget.fileName!
                      : imageFileName(widget.path),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white),
                ),
              ),
              if (widget.canReload)
                IconButton(
                  tooltip: '重新加载图片',
                  onPressed: _saving
                      ? null
                      : () => Navigator.of(context).pop(true),
                  icon: const Icon(Icons.refresh, color: Colors.white),
                ),
              IconButton(
                tooltip: '关闭图片',
                onPressed: _saving ? null : () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close, color: Colors.white),
              ),
            ],
          ),
          Expanded(
            child: Stack(
              alignment: Alignment.center,
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    onLongPress: _saving ? null : _requestSave,
                    child: InteractiveViewer(
                      minScale: 0.5,
                      maxScale: 5,
                      child: Center(
                        child: Image(
                          image: ResizeImage(
                            MemoryImage(widget.bytes),
                            width: 2048,
                            height: 2048,
                            policy: ResizeImagePolicy.fit,
                          ),
                          fit: BoxFit.contain,
                          gaplessPlayback: true,
                          frameBuilder: (context, child, frame, synchronous) {
                            if (synchronous || frame != null) return child;
                            return const Center(
                              child: SizedBox.square(
                                dimension: 28,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2.5,
                                ),
                              ),
                            );
                          },
                          errorBuilder: (_, _, _) => const Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.broken_image_outlined,
                                color: codexMuted,
                                size: 36,
                              ),
                              SizedBox(height: 8),
                              Text(
                                '文件不是可显示的图片',
                                style: TextStyle(color: codexMuted),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (_saving)
                  const Material(
                    color: codexRaised,
                    borderRadius: BorderRadius.all(Radius.circular(7)),
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
                      ),
                      child: SizedBox.square(
                        dimension: 22,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
  );

  Future<void> _requestSave() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('保存图片'),
        content: const Text('保存到手机？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _saving = true);
    await widget.onSave();
    if (mounted) setState(() => _saving = false);
  }
}

Future<void> _confirmAndOpenLink(BuildContext context, String value) async {
  if (ConversationDeepLink.tryParse(value.trim()) != null) {
    final controller = ProviderScope.containerOf(
      context,
      listen: false,
    ).read(appControllerProvider.notifier);
    await handleConversationDeepLink(context, controller, value.trim());
    return;
  }
  final uri = Uri.tryParse(value.trim());
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    _showTransientNotice(context, '只支持打开 HTTP 或 HTTPS 链接');
    return;
  }
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('打开链接'),
      content: SelectionArea(child: _SelectablePlainText(uri.toString())),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('打开'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return;
  try {
    final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!opened && context.mounted) _showTransientNotice(context, '无法打开链接');
  } catch (error) {
    if (context.mounted) {
      _showTransientNotice(context, _displayError(error, '无法打开链接'));
    }
  }
}

void _showTransientNotice(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

String _displayError(Object error, String fallback) {
  final message = error
      .toString()
      .replaceFirst(RegExp(r'^[^:]+:\s*'), '')
      .trim();
  return message.isEmpty ? fallback : message;
}

Future<Uint8List> _readPickedFile(
  PlatformFile file, {
  required int maxBytes,
}) async {
  final sizeError = maxBytes == maxInlineTextAttachmentBytes
      ? '文本附件不能超过 512 KB'
      : '附件不能超过 20 MB';
  if (file.size > maxBytes) throw StateError(sizeError);
  final direct = file.bytes;
  if (direct != null) {
    if (direct.isEmpty) throw StateError('附件不能为空');
    if (direct.length > maxBytes) throw StateError(sizeError);
    return direct;
  }
  final stream = file.readStream;
  if (stream == null) throw StateError('无法读取附件');
  final output = BytesBuilder(copy: false);
  var total = 0;
  await for (final chunk in stream) {
    total += chunk.length;
    if (total > maxBytes) throw StateError(sizeError);
    output.add(chunk);
  }
  final bytes = output.takeBytes();
  if (bytes.isEmpty) throw StateError('附件不能为空');
  return bytes;
}

class _CodeBlock extends StatelessWidget {
  const _CodeBlock(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    constraints: const BoxConstraints(maxHeight: 260),
    padding: const EdgeInsets.all(9),
    decoration: BoxDecoration(
      color: codexBackground,
      borderRadius: BorderRadius.circular(5),
      border: Border.all(color: codexBorder),
    ),
    child: SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: _SelectablePlainText(
        text,
        style: const TextStyle(
          fontFamily: 'monospace',
          fontSize: 12,
          color: codexMuted,
          letterSpacing: 0,
        ),
      ),
    ),
  );
}

class _SendingMessageIcon extends StatefulWidget {
  const _SendingMessageIcon();

  @override
  State<_SendingMessageIcon> createState() => _SendingMessageIconState();
}

class _SendingMessageIconState extends State<_SendingMessageIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _rotation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat();

  @override
  void dispose() {
    _rotation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RotationTransition(
    key: const Key('composer-sending-indicator'),
    turns: _rotation,
    child: const Icon(Icons.sync_rounded, size: 20),
  );
}

class _QueuedMessagesPanel extends StatelessWidget {
  const _QueuedMessagesPanel({
    required this.messages,
    required this.enabled,
    required this.onDelete,
    required this.onEdit,
    required this.onSteer,
  });

  final List<QueuedMessage> messages;
  final bool enabled;
  final ValueChanged<String> onDelete;
  final Future<void> Function(QueuedMessage message) onEdit;
  final Future<void> Function(String id) onSteer;

  @override
  Widget build(BuildContext context) {
    final keyboardVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Material(
      key: const Key('queued-messages-panel'),
      color: _workRaised,
      shape: RoundedRectangleBorder(
        side: const BorderSide(color: _workBorder),
        borderRadius: BorderRadius.circular(8),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: keyboardVisible ? 112 : 180),
        child: ListView.separated(
          key: const Key('queued-messages-list'),
          shrinkWrap: true,
          primary: false,
          padding: EdgeInsets.zero,
          itemCount: messages.length,
          separatorBuilder: (_, _) =>
              const Divider(height: 1, color: _workBorder),
          itemBuilder: (context, index) {
            final message = messages[index];
            final editable = enabled && !message.sending && !message.editing;
            final status = message.sending
                ? '正在发送'
                : message.editing
                ? '正在编辑'
                : message.error != null
                ? message.error!
                : '排队 ${index + 1}';
            final attachmentNames = message.attachments
                .map((item) => item.name)
                .join('、');
            final preview = message.text.trim().isEmpty
                ? attachmentNames
                : message.text.trim();
            return Padding(
              key: ValueKey('queued-message:${message.id}'),
              padding: const EdgeInsets.fromLTRB(9, 4, 2, 4),
              child: Row(
                children: [
                  Icon(
                    message.attachments.isEmpty
                        ? Icons.playlist_add
                        : Icons.attach_file,
                    size: 16,
                    color: codexMuted,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Tooltip(
                      message: [
                        message.text,
                        attachmentNames,
                        status,
                      ].where((part) => part.isNotEmpty).join('\n'),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            preview,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(
                            message.attachments.isEmpty
                                ? status
                                : '$status · ${message.attachments.length} 个附件',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(
                                  color: message.error == null
                                      ? codexMuted
                                      : codexRed,
                                ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  TextButton(
                    key: ValueKey('queued-message-steer:${message.id}'),
                    onPressed: editable
                        ? () => unawaited(onSteer(message.id))
                        : null,
                    style: TextButton.styleFrom(
                      minimumSize: const Size(40, 36),
                      padding: const EdgeInsets.symmetric(horizontal: 5),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    child: const Text('引导', maxLines: 1),
                  ),
                  SizedBox.square(
                    dimension: 36,
                    child: IconButton(
                      key: ValueKey('queued-message-delete:${message.id}'),
                      tooltip: '删除待发送消息',
                      padding: EdgeInsets.zero,
                      onPressed: editable ? () => onDelete(message.id) : null,
                      icon: const Icon(Icons.delete_outline, size: 18),
                    ),
                  ),
                  SizedBox.square(
                    dimension: 36,
                    child: PopupMenuButton<String>(
                      key: ValueKey('queued-message-menu:${message.id}'),
                      tooltip: '待发送消息操作',
                      enabled: editable,
                      padding: EdgeInsets.zero,
                      icon: const Icon(Icons.more_horiz, size: 18),
                      color: _workPopupSurface,
                      shape: _workPopupShape,
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'edit', child: Text('编辑')),
                      ],
                      onSelected: (_) => unawaited(onEdit(message)),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _QueuedMessageEditor extends StatefulWidget {
  const _QueuedMessageEditor({
    required this.message,
    required this.prepareAttachments,
    required this.onSave,
    this.imagePicker,
  });

  final QueuedMessage message;
  final ImagePicker? imagePicker;
  final List<PendingAttachment> Function(
    List<LocalAttachmentUpload> uploads,
    List<PendingAttachment> existing,
  )
  prepareAttachments;
  final bool Function(String text, List<PendingAttachment> attachments) onSave;

  @override
  State<_QueuedMessageEditor> createState() => _QueuedMessageEditorState();
}

class _QueuedMessageEditorState extends State<_QueuedMessageEditor> {
  late final TextEditingController _text;
  late List<PendingAttachment> _attachments;
  bool _preparing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _text = TextEditingController(text: widget.message.text);
    _attachments = List.of(widget.message.attachments);
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _addAttachments(String source) async {
    if (_preparing) return;
    final slots = maxPendingAttachmentCount - _attachments.length;
    if (slots <= 0) {
      setState(() => _error = '每条消息最多保留 $maxPendingAttachmentCount 个附件');
      return;
    }
    setState(() {
      _preparing = true;
      _error = null;
    });
    try {
      final uploads = <LocalAttachmentUpload>[];
      if (source == 'file') {
        final result = await FilePicker.pickFiles(
          dialogTitle: '选择文件',
          type: FileType.any,
          allowMultiple: true,
          withReadStream: true,
          readSequential: true,
        );
        if (result == null || !mounted) return;
        if (result.files.length > slots) {
          throw StateError('每条消息最多保留 $maxPendingAttachmentCount 个附件');
        }
        var bytesRead = 0;
        for (final file in result.files) {
          final mime = attachmentMimeType(file.name);
          final text = isTextAttachment(file.name, mime);
          final bytes = await _readPickedFile(
            file,
            maxBytes: text
                ? maxInlineTextAttachmentBytes
                : maxLocalAttachmentBytes,
          );
          bytesRead += bytes.length;
          if (bytesRead > maxPendingAttachmentTotalBytes) {
            throw StateError('附件总大小不能超过 40 MB');
          }
          uploads.add(
            LocalAttachmentUpload(
              name: file.name,
              bytes: bytes,
              mimeType: mime,
              textContent: text
                  ? utf8.decode(bytes, allowMalformed: true)
                  : null,
            ),
          );
        }
      } else {
        final images = source == 'camera'
            ? [?await takeCompressedPhoto(widget.imagePicker ?? ImagePicker())]
            : await pickCompressedGalleryImages(
                widget.imagePicker ?? ImagePicker(),
                limit: slots,
              );
        if (!mounted) return;
        if (images.length > slots) {
          throw StateError('每条消息最多保留 $maxPendingAttachmentCount 个附件');
        }
        var bytesRead = 0;
        for (final image in images) {
          final upload = await imagePickerAttachment(image);
          bytesRead += upload.bytes.length;
          if (bytesRead > maxPendingAttachmentTotalBytes) {
            throw StateError('附件总大小不能超过 40 MB');
          }
          uploads.add(upload);
        }
      }
      if (!mounted || uploads.isEmpty) return;
      final attachments = widget.prepareAttachments(uploads, _attachments);
      setState(() => _attachments = List.of(attachments));
    } catch (error) {
      if (mounted) setState(() => _error = _displayError(error, '准备附件失败'));
    } finally {
      if (mounted) setState(() => _preparing = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    key: const Key('queued-message-editor'),
    title: const Text('编辑待发送消息'),
    insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    scrollable: true,
    content: SizedBox(
      width: 440,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            key: const Key('queued-message-edit-input'),
            controller: _text,
            minLines: 2,
            maxLines: 5,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(hintText: '消息内容'),
          ),
          for (final attachment in _attachments)
            Row(
              key: ValueKey('queued-edit-attachment:${attachment.id}'),
              children: [
                Icon(
                  attachment.mimeType.startsWith('image/')
                      ? Icons.image_outlined
                      : Icons.description_outlined,
                  size: 18,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    attachment.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  key: ValueKey('queued-edit-remove:${attachment.id}'),
                  tooltip: '移除附件',
                  onPressed: _preparing
                      ? null
                      : () => setState(() {
                          _attachments.removeWhere(
                            (item) => item.id == attachment.id,
                          );
                        }),
                  icon: const Icon(Icons.close, size: 18),
                ),
              ],
            ),
          PopupMenuButton<String>(
            key: const Key('queued-edit-add-attachment'),
            enabled: !_preparing,
            tooltip: '添加附件',
            onSelected: (source) => unawaited(_addAttachments(source)),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'camera', child: Text('拍照')),
              PopupMenuItem(value: 'image', child: Text('选择图片')),
              PopupMenuItem(value: 'file', child: Text('选择文件')),
            ],
            child: const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('＋ 添加附件', style: TextStyle(color: _workLink)),
            ),
          ),
          if (_preparing) const LinearProgressIndicator(minHeight: 2),
          if (_error case final error?)
            Text(error, style: const TextStyle(color: codexRed)),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
      TextButton(
        key: const Key('queued-message-save'),
        onPressed:
            _preparing || (_text.text.trim().isEmpty && _attachments.isEmpty)
            ? null
            : () {
                if (widget.onSave(_text.text, List.of(_attachments))) {
                  Navigator.of(context).pop();
                } else {
                  setState(() => _error = '未能保存，请检查消息或重新打开队列');
                }
              },
        child: const Text('保存'),
      ),
    ],
  );
}

class _Composer extends StatelessWidget {
  const _Composer({
    required this.state,
    required this.controller,
    required this.focusNode,
    required this.attachmentBusy,
    required this.onChanged,
    required this.onTakePhoto,
    required this.onAttachImage,
    required this.onAttachFile,
    required this.onRemoveAttachment,
    required this.onSend,
    required this.onStop,
    required this.onModelTap,
    required this.onPermissionTap,
    required this.onAction,
    required this.onEditGoal,
    required this.onToggleGoal,
    required this.onClearGoal,
    required this.onDeleteQueued,
    required this.onEditQueued,
    required this.onSteerQueued,
  });

  final AppUiState state;
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool attachmentBusy;
  final ValueChanged<String> onChanged;
  final VoidCallback onTakePhoto;
  final VoidCallback onAttachImage;
  final VoidCallback onAttachFile;
  final ValueChanged<String> onRemoveAttachment;
  final VoidCallback onSend;
  final Future<void> Function() onStop;
  final VoidCallback onModelTap;
  final Future<void> Function() onPermissionTap;
  final Future<void> Function(String action) onAction;
  final Future<void> Function() onEditGoal;
  final Future<void> Function() onToggleGoal;
  final Future<void> Function() onClearGoal;
  final ValueChanged<String> onDeleteQueued;
  final Future<void> Function(QueuedMessage message) onEditQueued;
  final Future<void> Function(String id) onSteerQueued;

  @override
  Widget build(BuildContext context) {
    final hasContent =
        controller.text.trim().isNotEmpty || state.attachments.isNotEmpty;
    final showStop =
        !state.messageSending &&
        !hasContent &&
        (state.running || state.attachmentUploading || state.submitting);
    final actionEnabled =
        !state.loading &&
        !state.messageSending &&
        (showStop
            ? state.activeAgentCapabilities.interruptTurn
            : hasContent && !attachmentBusy);
    final actionActive = actionEnabled || state.messageSending;
    final permissionColor = state.approvalMode == ApprovalMode.fullAccess
        ? _workAmber
        : codexMuted;
    final selectedModel = selectedAgentModel(state.models, state.selectedModel);
    final persistentEffortSelected =
        state.activeAgent == AgentKind.codex &&
        state.selectedEffort == 'persistent' &&
        selectedModel?.efforts.contains('persistent') == true;
    final profile = state.profiles
        .where((candidate) => candidate.id == state.selectedProfileId)
        .firstOrNull;
    final customModels =
        profile?.modelSettings(state.activeAgent).customModels ??
        const <CustomModelDefinition>[];
    final customModelWindow = state.activeAgent == AgentKind.claudeCode
        ? explicitCustomContextWindow(selectedModel, customModels)
        : 0;
    // 全局压缩窗口：配置页设置的 contextLimit，会写入 CLAUDE_CODE_AUTO_COMPACT_WINDOW
    // 优先从 profile 读取（已保存的配置），如果没有则回退到 state.agentSettings（配置对话框中）
    final compactionWindow = state.activeAgent == AgentKind.claudeCode
        ? (profile?.modelSettings(state.activeAgent).contextWindowTokens ??
              state.agentSettings?.contextWindowTokens ??
              0)
        : 0;
    return AnimatedPadding(
      duration: const Duration(milliseconds: 170),
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Material(
        color: codexBackground,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (state.activeGoal != null) ...[
                  _ThreadGoalBar(
                    goal: state.activeGoal!,
                    mutationInProgress: state.submitting,
                    onEdit: onEditGoal,
                    onTogglePause: onToggleGoal,
                    onDelete: onClearGoal,
                  ),
                  const SizedBox(height: 6),
                ],
                if (state.queuedMessages.isNotEmpty) ...[
                  _QueuedMessagesPanel(
                    messages: state.queuedMessages,
                    enabled: !state.loading,
                    onDelete: onDeleteQueued,
                    onEdit: onEditQueued,
                    onSteer: onSteerQueued,
                  ),
                  const SizedBox(height: 6),
                ],
                Container(
                  key: const Key('composer-surface'),
                  width: double.infinity,
                  decoration: BoxDecoration(
                    color: const Color(0xFF1B1B1B),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: _workBorder),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (state.attachments.isNotEmpty) ...[
                        SizedBox(
                          height: 34,
                          child: ListView.separated(
                            scrollDirection: Axis.horizontal,
                            itemCount: state.attachments.length,
                            separatorBuilder: (_, _) =>
                                const SizedBox(width: 6),
                            itemBuilder: (context, index) {
                              final attachment = state.attachments[index];
                              return InputChip(
                                key: ValueKey(attachment.id),
                                avatar: Icon(
                                  attachment.mimeType.startsWith('image/')
                                      ? Icons.image_outlined
                                      : Icons.description_outlined,
                                  size: 16,
                                ),
                                label: ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxWidth: 150,
                                  ),
                                  child: Text(
                                    attachment.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                onDeleted: attachmentBusy
                                    ? null
                                    : () => onRemoveAttachment(attachment.id),
                                visualDensity: VisualDensity.compact,
                              );
                            },
                          ),
                        ),
                        const SizedBox(height: 5),
                      ],
                      if (attachmentBusy || state.attachmentUploading) ...[
                        const LinearProgressIndicator(minHeight: 2),
                        Text(
                          attachmentBusy ? '正在准备附件…' : '正在上传待发送消息的附件…',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 6),
                      ],
                      TextField(
                        key: const Key('composer-input'),
                        controller: controller,
                        focusNode: focusNode,
                        enabled: !state.loading,
                        minLines: 3,
                        maxLines: 6,
                        textInputAction: TextInputAction.newline,
                        onChanged: onChanged,
                        decoration: InputDecoration(
                          hintText: state.running ? '输入消息，发送后排队' : '描述任务',
                          filled: false,
                          border: InputBorder.none,
                          enabledBorder: InputBorder.none,
                          focusedBorder: InputBorder.none,
                          disabledBorder: InputBorder.none,
                          errorBorder: InputBorder.none,
                          focusedErrorBorder: InputBorder.none,
                          isDense: true,
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          SizedBox.square(
                            dimension: 36,
                            child: PopupMenuButton<String>(
                              key: const Key('composer-attachment-menu'),
                              tooltip: '添加附件',
                              enabled: !state.loading && !attachmentBusy,
                              padding: EdgeInsets.zero,
                              iconSize: 20,
                              color: _workPopupSurface,
                              surfaceTintColor: Colors.transparent,
                              shadowColor: Colors.black87,
                              elevation: 12,
                              constraints: const BoxConstraints(
                                minWidth: 112,
                                maxWidth: 184,
                              ),
                              menuPadding: const EdgeInsets.symmetric(
                                vertical: 6,
                              ),
                              shape: _workPopupShape,
                              onSelected: (value) {
                                if (value == 'camera') {
                                  onTakePhoto();
                                } else if (value == 'image') {
                                  onAttachImage();
                                } else if (value == 'file') {
                                  onAttachFile();
                                }
                              },
                              itemBuilder: (context) => const [
                                PopupMenuItem(
                                  value: 'camera',
                                  child: _ThreadMutationRouteGuard(
                                    child: ListTile(
                                      dense: true,
                                      contentPadding: EdgeInsets.zero,
                                      leading: Icon(
                                        Icons.photo_camera_outlined,
                                      ),
                                      title: Text('拍照'),
                                    ),
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'image',
                                  child: _ThreadMutationRouteGuard(
                                    child: ListTile(
                                      dense: true,
                                      contentPadding: EdgeInsets.zero,
                                      leading: Icon(Icons.image_outlined),
                                      title: Text('选择图片'),
                                    ),
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'file',
                                  child: _ThreadMutationRouteGuard(
                                    child: ListTile(
                                      dense: true,
                                      contentPadding: EdgeInsets.zero,
                                      leading: Icon(Icons.folder_open_outlined),
                                      title: Text('选择文件'),
                                    ),
                                  ),
                                ),
                              ],
                              icon: const Icon(Icons.add),
                            ),
                          ),
                          SizedBox.square(
                            dimension: 36,
                            child: PopupMenuButton<String>(
                              key: const Key('composer-action-menu'),
                              tooltip: '会话操作',
                              enabled: !state.loading && !attachmentBusy,
                              padding: EdgeInsets.zero,
                              iconSize: 20,
                              position: PopupMenuPosition.over,
                              offset: Offset(
                                0,
                                -_composerActionMenuHeight(state) - 28,
                              ),
                              constraints: const BoxConstraints(
                                minWidth: 144,
                                maxWidth: 144,
                              ),
                              popUpAnimationStyle: AnimationStyle.noAnimation,
                              onSelected: (value) => unawaited(onAction(value)),
                              itemBuilder: (context) => [
                                if (state.activeAgentCapabilities.threadGoals)
                                  PopupMenuItem(
                                    value: 'goal',
                                    enabled: !state.submitting,
                                    child: _ComposerPopupMenuRow(
                                      icon: Icons.track_changes,
                                      label: state.activeGoal == null
                                          ? '设置目标'
                                          : '编辑目标',
                                    ),
                                  ),
                                if (state.activeGoal != null &&
                                    (state.activeGoal!.status ==
                                            ThreadGoalStatus.active ||
                                        state.activeGoal!.status ==
                                            ThreadGoalStatus.paused))
                                  PopupMenuItem(
                                    value: 'toggle-goal',
                                    enabled: !state.submitting,
                                    child: _ComposerPopupMenuRow(
                                      icon:
                                          state.activeGoal!.status ==
                                              ThreadGoalStatus.paused
                                          ? Icons.play_circle_outline
                                          : Icons.pause_circle_outline,
                                      label:
                                          state.activeGoal!.status ==
                                              ThreadGoalStatus.paused
                                          ? '继续目标'
                                          : '暂停目标',
                                    ),
                                  ),
                                if (state.activeGoal != null)
                                  PopupMenuItem(
                                    value: 'clear-goal',
                                    enabled: !state.submitting,
                                    child: const _ComposerPopupMenuRow(
                                      icon: Icons.delete_outline,
                                      label: '删除目标',
                                    ),
                                  ),
                                if (state
                                        .activeAgentCapabilities
                                        .compactThread ||
                                    state.activeAgentCapabilities.models ||
                                    state.activeAgentCapabilities.approvals)
                                  const PopupMenuDivider(height: 1),
                                if (state.activeAgentCapabilities.compactThread)
                                  PopupMenuItem(
                                    value: 'compact',
                                    enabled:
                                        !state.loading &&
                                        !state.submitting &&
                                        !state.running,
                                    child: const _ComposerPopupMenuRow(
                                      icon: Icons.pending,
                                      label: '压缩会话',
                                    ),
                                  ),
                                if (state.activeAgentCapabilities.models)
                                  const PopupMenuItem(
                                    value: 'model',
                                    child: _ComposerPopupMenuRow(
                                      icon: Icons.smart_toy,
                                      label: '选择模型',
                                    ),
                                  ),
                                if (state.activeAgentCapabilities.approvals)
                                  PopupMenuItem(
                                    value: 'permissions',
                                    child: _ComposerPopupMenuRow(
                                      icon: _approvalModeIcon(
                                        state.approvalMode,
                                      ),
                                      label: '权限',
                                    ),
                                  ),
                              ],
                              icon: const Icon(Icons.more_vert),
                            ),
                          ),
                          if (state.activeAgentCapabilities.approvals)
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 64),
                              child: SizedBox(
                                height: 36,
                                child: TextButton(
                                  key: const Key('composer-permission-button'),
                                  onPressed: state.submitting
                                      ? null
                                      : () => unawaited(onPermissionTap()),
                                  style: TextButton.styleFrom(
                                    foregroundColor: permissionColor,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 2,
                                    ),
                                    minimumSize: Size.zero,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        _approvalModeIcon(state.approvalMode),
                                        size: 16,
                                      ),
                                      const SizedBox(width: 3),
                                      Flexible(
                                        child: FittedBox(
                                          fit: BoxFit.scaleDown,
                                          child: Text(
                                            '权限',
                                            maxLines: 1,
                                            style: Theme.of(
                                              context,
                                            ).textTheme.labelMedium,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          Expanded(
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                _ContextUsageButton(
                                  usage: displayedContextUsage(
                                    agent: state.activeAgent,
                                    usage: state.tokenUsage,
                                  ),
                                  claude:
                                      state.activeAgent == AgentKind.claudeCode,
                                  customModelWindow: customModelWindow,
                                  compactionWindow: compactionWindow,
                                ),
                                if (state.activeAgentCapabilities.models) ...[
                                  const SizedBox(width: 4),
                                  Flexible(
                                    child: InkWell(
                                      key: const Key('composer-model-button'),
                                      onTap: state.loading ? null : onModelTap,
                                      borderRadius: BorderRadius.circular(5),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 2,
                                          vertical: 7,
                                        ),
                                        child: FittedBox(
                                          fit: BoxFit.scaleDown,
                                          alignment: Alignment.centerRight,
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              if (persistentEffortSelected) ...[
                                                const Tooltip(
                                                  message: '持续模式',
                                                  child: Icon(
                                                    Icons.all_inclusive,
                                                    size: 15,
                                                    color: _persistentAccent,
                                                  ),
                                                ),
                                                const SizedBox(width: 3),
                                              ],
                                              Text(
                                                modelSelectionLabel(
                                                  state.models,
                                                  state.selectedModel,
                                                  state.selectedEffort,
                                                ),
                                                key: const Key(
                                                  'composer-model-label',
                                                ),
                                                maxLines: 1,
                                                softWrap: false,
                                                textAlign: TextAlign.right,
                                                style: Theme.of(
                                                  context,
                                                ).textTheme.bodySmall,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const SizedBox(width: 4),
                          SizedBox.square(
                            dimension: 36,
                            child: IconButton(
                              key: const Key('composer-send-button'),
                              tooltip: state.messageSending
                                  ? '发送中'
                                  : showStop
                                  ? '停止'
                                  : '发送',
                              onPressed: actionEnabled
                                  ? showStop
                                        ? () => unawaited(onStop())
                                        : onSend
                                  : null,
                              style: IconButton.styleFrom(
                                backgroundColor: actionActive
                                    ? codexText
                                    : const Color(0xFF555555),
                                disabledBackgroundColor: actionActive
                                    ? codexText
                                    : const Color(0xFF555555),
                                foregroundColor: const Color(0xFF171717),
                                disabledForegroundColor: state.messageSending
                                    ? const Color(0xFF171717)
                                    : const Color(0xFFB0B0B0),
                                shape: const CircleBorder(),
                                minimumSize: const Size.square(36),
                                padding: EdgeInsets.zero,
                              ),
                              icon: state.messageSending
                                  ? const _SendingMessageIcon()
                                  : Icon(
                                      showStop
                                          ? Icons.stop_rounded
                                          : Icons.arrow_upward_rounded,
                                      size: showStop ? 18 : 20,
                                    ),
                            ),
                          ),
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
    );
  }
}

class _ExternallyOwnedThreadBanner extends StatelessWidget {
  const _ExternallyOwnedThreadBanner({
    required this.loading,
    required this.onRetry,
    required this.allowTakeover,
    required this.onTakeover,
  });

  final bool loading;
  final Future<void> Function() onRetry;
  final bool allowTakeover;
  final Future<void> Function() onTakeover;

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    minimum: const EdgeInsets.fromLTRB(10, 8, 10, 12),
    child: Semantics(
      liveRegion: true,
      child: Container(
        key: const Key('work-thread-read-only-banner'),
        padding: const EdgeInsets.fromLTRB(12, 12, 6, 12),
        decoration: BoxDecoration(
          color: _workPopupSurface,
          border: Border.all(color: const Color(0xFF505050)),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.lock_outline, size: 20),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        '已在另一个应用中打开',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '请先在那边关闭会话，才能在这里继续。',
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: Wrap(
                spacing: 2,
                runSpacing: 0,
                alignment: WrapAlignment.end,
                children: [
                  TextButton.icon(
                    key: const Key('retry-active-thread'),
                    onPressed: loading ? null : () => unawaited(onRetry()),
                    icon: loading
                        ? const SizedBox.square(
                            dimension: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh, size: 16),
                    label: const Text('重试'),
                  ),
                  if (allowTakeover)
                    TextButton.icon(
                      key: const Key('takeover-active-thread'),
                      onPressed: loading ? null : () => unawaited(onTakeover()),
                      icon: const Icon(Icons.power_settings_new, size: 16),
                      label: const Text('强制接管'),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

enum _RepairAction { reconnect, rebuild, newThread, restore }

class _RepairOptionsDialog extends ConsumerWidget {
  const _RepairOptionsDialog();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // A different Codex task can start while the dialog is open.
    ref.watch(appControllerProvider);
    final controller = ref.read(appControllerProvider.notifier);
    final originalBlock = controller.originalRepairBlockReason;
    final historyBlock = controller.historyRepairBlockReason;
    final canRepair = controller.canRepairActiveThread;
    final theme = Theme.of(context);
    final reason = !canRepair
        ? '请等待当前会话空闲并连接后再试。'
        : originalBlock ?? historyBlock;

    Widget option(
      _RepairAction action,
      IconData icon,
      String title,
      String detail, {
      String? badge,
      bool blocked = false,
    }) {
      final enabled = canRepair && !blocked;
      return ListTile(
        enabled: enabled,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        minLeadingWidth: 20,
        horizontalTitleGap: 12,
        titleAlignment: ListTileTitleAlignment.top,
        leading: Icon(icon, size: 22),
        title: Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(title),
            if (badge != null)
              Text(
                badge,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: !enabled
                      ? codexMuted
                      : action == _RepairAction.reconnect
                      ? codexGreen
                      : codexAmber,
                ),
              ),
          ],
        ),
        subtitle: Text(detail, style: theme.textTheme.bodySmall),
        onTap: enabled ? () => Navigator.of(context).pop(action) : null,
      );
    }

    return AlertDialog(
      scrollable: true,
      insetPadding: const EdgeInsets.all(16),
      title: const Text('选择修复方式'),
      contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (reason != null)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(reason, style: const TextStyle(color: codexAmber)),
              ),
            option(
              _RepairAction.reconnect,
              Icons.refresh,
              '重新连接',
              '重启本应用在当前服务器上的 Codex 连接。保留原会话，不修改历史，不自动重发消息。',
              badge: '推荐',
              blocked: originalBlock != null,
            ),
            option(
              _RepairAction.rebuild,
              Icons.build_outlined,
              '原地修复',
              '自动备份，解除旧响应 ID 的关联，保留原会话和历史消息。',
              badge: '高级',
              blocked: historyBlock != null,
            ),
            option(
              _RepairAction.newThread,
              Icons.add_comment_outlined,
              '新建对话恢复',
              '用最近的可读消息作为新对话的背景，保留原对话。',
            ),
            const Divider(),
            TextButton.icon(
              onPressed: !canRepair || historyBlock != null
                  ? null
                  : () => Navigator.of(context).pop(_RepairAction.restore),
              style: TextButton.styleFrom(foregroundColor: codexMuted),
              icon: const Icon(Icons.restore, size: 18),
              label: const Text('恢复上次备份'),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
      ],
    );
  }
}

/// Dismiss a conversation-scoped surface on navigation; writable actions also
/// dismiss when ownership changes.
class _ThreadMutationRouteGuard extends ConsumerStatefulWidget {
  const _ThreadMutationRouteGuard({
    required this.child,
    this.allowReadOnly = false,
  });

  final Widget child;
  final bool allowReadOnly;

  @override
  ConsumerState<_ThreadMutationRouteGuard> createState() =>
      _ThreadMutationRouteGuardState();
}

class _ThreadMutationRouteGuardState
    extends ConsumerState<_ThreadMutationRouteGuard> {
  late final (String?, AgentKind, String?, AppScreen) _scope;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    final state = ref.read(appControllerProvider);
    _scope = (
      state.selectedProfileId,
      state.activeAgent,
      state.activeThread?.id,
      state.screen,
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(appControllerProvider);
    final blocked =
        (!widget.allowReadOnly && state.isThreadReadOnly) ||
        _scope !=
            (
              state.selectedProfileId,
              state.activeAgent,
              state.activeThread?.id,
              state.screen,
            );
    if (blocked && !_closing) {
      _closing = true;
      final route = ModalRoute.of(context);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route?.isActive == true) route!.navigator!.removeRoute(route);
      });
    }
    return IgnorePointer(ignoring: blocked, child: widget.child);
  }
}

class _WorkPopupMenuRow extends StatelessWidget {
  const _WorkPopupMenuRow({
    required this.icon,
    required this.label,
    this.submenu = false,
    this.allowReadOnly = false,
  });

  final IconData icon;
  final String label;
  final bool submenu;
  final bool allowReadOnly;

  @override
  Widget build(BuildContext context) {
    return _ThreadMutationRouteGuard(
      allowReadOnly: allowReadOnly,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: [
            Icon(icon, size: 24),
            const SizedBox(width: 12),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyLarge,
              ),
            ),
            if (submenu) ...[
              const Spacer(),
              const Icon(Icons.chevron_right, size: 18),
            ],
          ],
        ),
      ),
    );
  }
}

class _ComposerPopupMenuRow extends StatelessWidget {
  const _ComposerPopupMenuRow({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => _ThreadMutationRouteGuard(
    child: Row(
      children: [
        Icon(icon, size: 22),
        const SizedBox(width: 12),
        Flexible(
          child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ),
      ],
    ),
  );
}

double _composerActionMenuHeight(AppUiState state) {
  var itemCount = 0;
  if (state.activeAgentCapabilities.threadGoals) itemCount += 1;
  if (state.activeGoal != null &&
      (state.activeGoal!.status == ThreadGoalStatus.active ||
          state.activeGoal!.status == ThreadGoalStatus.paused)) {
    itemCount += 1;
  }
  if (state.activeGoal != null) itemCount += 1;
  if (state.activeAgentCapabilities.compactThread) itemCount += 1;
  if (state.activeAgentCapabilities.models) itemCount += 1;
  if (state.activeAgentCapabilities.approvals) itemCount += 1;
  final hasDivider =
      state.activeAgentCapabilities.compactThread ||
      state.activeAgentCapabilities.models ||
      state.activeAgentCapabilities.approvals;
  return itemCount * 48.0 + (hasDivider ? 1.0 : 0.0) + 16.0;
}

class _ThreadGoalBar extends StatelessWidget {
  const _ThreadGoalBar({
    required this.goal,
    required this.mutationInProgress,
    required this.onEdit,
    required this.onTogglePause,
    required this.onDelete,
  });

  final ThreadGoal goal;
  final bool mutationInProgress;
  final Future<void> Function() onEdit;
  final Future<void> Function() onTogglePause;
  final Future<void> Function() onDelete;

  @override
  Widget build(BuildContext context) {
    final canToggle =
        goal.status == ThreadGoalStatus.active ||
        goal.status == ThreadGoalStatus.paused;
    final paused = goal.status == ThreadGoalStatus.paused;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(10, 6, 3, 6),
      decoration: BoxDecoration(
        color: codexRaised,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: codexBorder),
      ),
      child: Row(
        children: [
          Icon(
            Icons.track_changes_outlined,
            size: 18,
            color: _goalStatusColor(goal.status),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  goal.objective,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                Text(
                  _goalSummary(goal),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: _goalStatusColor(goal.status),
                  ),
                ),
              ],
            ),
          ),
          if (mutationInProgress)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 10),
              child: SizedBox.square(
                dimension: 17,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else ...[
            IconButton(
              tooltip: '编辑目标',
              visualDensity: VisualDensity.compact,
              onPressed: () => unawaited(onEdit()),
              icon: const Icon(Icons.edit_outlined, size: 18),
            ),
            if (canToggle)
              IconButton(
                tooltip: paused ? '继续目标' : '暂停目标',
                visualDensity: VisualDensity.compact,
                onPressed: () => unawaited(onTogglePause()),
                icon: Icon(
                  paused
                      ? Icons.play_circle_outline
                      : Icons.pause_circle_outline,
                  size: 19,
                ),
              ),
            IconButton(
              tooltip: '删除目标',
              visualDensity: VisualDensity.compact,
              onPressed: () => unawaited(onDelete()),
              icon: const Icon(Icons.delete_outline, size: 18),
            ),
          ],
        ],
      ),
    );
  }
}

IconData _approvalModeIcon(ApprovalMode mode) => switch (mode) {
  ApprovalMode.requestApproval => Icons.shield_outlined,
  ApprovalMode.autoApprove => Icons.verified_user_outlined,
  ApprovalMode.fullAccess => Icons.warning_amber_rounded,
};

String _goalSummary(ThreadGoal goal) {
  final values = <String>[_goalStatusLabel(goal.status)];
  if (goal.timeUsedSeconds > 0) {
    final duration = Duration(seconds: goal.timeUsedSeconds);
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60);
    values.add(hours > 0 ? '$hours时$minutes分' : '$minutes分钟');
  }
  if (goal.tokensUsed > 0) {
    values.add('${_formatTokens(goal.tokensUsed)} tokens');
  }
  return values.join(' · ');
}

String _goalStatusLabel(ThreadGoalStatus status) => switch (status) {
  ThreadGoalStatus.active => '进行中',
  ThreadGoalStatus.paused => '已暂停',
  ThreadGoalStatus.blocked => '已阻塞',
  ThreadGoalStatus.usageLimited => '用量受限',
  ThreadGoalStatus.budgetLimited => '预算受限',
  ThreadGoalStatus.complete => '已完成',
  ThreadGoalStatus.unknown => '未知状态',
};

Color _goalStatusColor(ThreadGoalStatus status) => switch (status) {
  ThreadGoalStatus.active => codexGreen,
  ThreadGoalStatus.paused => codexAmber,
  ThreadGoalStatus.blocked ||
  ThreadGoalStatus.usageLimited ||
  ThreadGoalStatus.budgetLimited => codexRed,
  ThreadGoalStatus.complete => codexBlue,
  ThreadGoalStatus.unknown => codexMuted,
};

class _ContextUsageButton extends StatelessWidget {
  const _ContextUsageButton({
    required this.usage,
    required this.claude,
    required this.customModelWindow,
    required this.compactionWindow,
  });

  final TokenUsage? usage;
  final bool claude;
  final int customModelWindow;
  final int compactionWindow;

  @override
  Widget build(BuildContext context) {
    final modelWindow = usage?.modelContextWindow ?? 0;
    // 优先使用配置的压缩窗口计算圆环；未配置时回退到 CLI 返回的模型窗口
    final window = compactionWindow > 0 ? compactionWindow : modelWindow;
    // Codex reports the latest request's context usage in `last`; `total` is
    // cumulative thread accounting and would make the ring drift upward.
    final used = usage?.last.totalTokens ?? 0;
    final ratio = window > 0 ? (used / window).clamp(0.0, 1.0) : 0.0;
    final known = window > 0;
    final remaining = known ? (window - used).clamp(0, window) : 0;
    final usedPercent = (ratio * 100).floor();
    final remainingPercent = 100 - usedPercent;
    return PopupMenuButton<void>(
      tooltip: '上下文用量',
      padding: EdgeInsets.zero,
      position: PopupMenuPosition.over,
      offset: const Offset(82, -128),
      constraints: const BoxConstraints(minWidth: 196, maxWidth: 196),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      color: codexRaised,
      surfaceTintColor: Colors.transparent,
      menuPadding: EdgeInsets.zero,
      itemBuilder: (context) => [
        PopupMenuItem<void>(
          enabled: false,
          child: SizedBox(
            width: 164,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '背景信息窗口：',
                  style: Theme.of(
                    context,
                  ).textTheme.labelMedium?.copyWith(color: codexMuted),
                ),
                const SizedBox(height: 4),
                if (!known)
                  Text(
                    used > 0
                        ? '最近请求已用 ${_formatTokens(used)} 标记；上下文上限未知'
                        : '等待服务器返回上下文用量',
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: codexMuted),
                  )
                else ...[
                  Text(
                    '$usedPercent% 已用（剩余 $remainingPercent%）',
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '已用 ${_formatTokens(used)} 标记，剩余 '
                    '${_formatTokens(remaining)}，共 ${_formatTokens(window)}',
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: codexMuted),
                  ),
                ],
                if (claude) ...[
                  const SizedBox(height: 4),
                  Text(
                    _buildContextHint(
                      compactionWindow: compactionWindow,
                      modelWindow: modelWindow,
                      customModelWindow: customModelWindow,
                    ),
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: codexMuted),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
      child: SizedBox.square(
        key: const Key('composer-context-usage'),
        dimension: 32,
        child: Stack(
          alignment: Alignment.center,
          children: [
            CircularProgressIndicator(
              value: known ? ratio : 0,
              strokeWidth: 2,
              constraints: const BoxConstraints.tightFor(width: 20, height: 20),
              backgroundColor: const Color(0xFF555555),
              color: Colors.white.withValues(alpha: 0.94),
            ),
            SizedBox(
              width: 14,
              height: 8,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  known ? '$usedPercent%' : '?',
                  key: const Key('composer-context-percent'),
                  maxLines: 1,
                  style: TextStyle(
                    color: known ? codexText : codexMuted,
                    fontSize: 6.5,
                    height: 1,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _buildContextHint({
    required int compactionWindow,
    required int modelWindow,
    required int customModelWindow,
  }) {
    if (compactionWindow > 0) {
      // 配置了压缩窗口，圆环按压缩窗口计算
      final parts = <String>[
        '占用按配置的压缩窗口 ${_formatTokens(compactionWindow)} 计算',
      ];
      if (customModelWindow > 0) {
        parts.add('自定义模型参考上限 ${_formatTokens(customModelWindow)}');
      }
      if (modelWindow > 0 && modelWindow != compactionWindow) {
        parts.add('CLI 返回上限 ${_formatTokens(modelWindow)}');
      }
      return '${parts.join('；')}。';
    }
    if (customModelWindow > 0) {
      // 有自定义模型窗口但没配置压缩窗口，圆环按 CLI 返回的窗口计算
      return '自定义参考上限 ${_formatTokens(customModelWindow)}；占用按 Claude Code 返回的上限计算。';
    }
    // 都没有，显示默认提示
    return '最近请求的上下文用量，包含缓存输入；不是会话累计消耗。';
  }
}

String _formatTokens(int value) {
  final safe = value < 0 ? 0 : value;
  if (safe >= 1000000) {
    final scaled = safe / 1000000;
    return scaled >= 100
        ? '${scaled.floor()}m'
        : '${scaled.toStringAsFixed(1)}m';
  }
  if (safe >= 1000) {
    final scaled = safe / 1000;
    return scaled >= 100
        ? '${scaled.floor()}k'
        : '${scaled.toStringAsFixed(1)}k';
  }
  return safe.toString();
}
