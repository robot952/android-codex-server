part of 'app_controller.dart';

typedef _RepairContext = ({
  List<({bool assistant, String text})> messages,
  String draft,
  bool limited,
  bool attachments,
});

class _RepairFailure implements Exception {
  const _RepairFailure(this.message);
  final String message;
}

extension _ThreadRepair on AppController {
  bool get _repairSourceReady {
    final id = state.selectedProfileId;
    final thread = state.activeThread;
    if (state.screen != AppScreen.work ||
        state.activeAgent != AgentKind.codex ||
        id == null ||
        thread == null ||
        thread.id.isEmpty ||
        state.isThreadReadOnly ||
        !_forkSourceIdle ||
        state.olderTurnsLoading) {
      return false;
    }
    final key = AgentConnectionKey(profileId: id, agent: AgentKind.codex);
    return _isHostAndAgentConnected(key) && _agents.supportsThreadRepair(key);
  }

  Future<void> _repairActiveThread() async {
    if (!mounted || !canRepairActiveThread) return;
    final source = state.activeThread!;
    final key = AgentConnectionKey(
      profileId: state.selectedProfileId!,
      agent: AgentKind.codex,
    );
    final navigation = _sessionNavigationGenerations[key] ?? 0;
    final generation = _agents.generation(key);
    final remote = _agents.remoteGeneration(key);
    final selected = state.selectedModel;
    final effort = state.selectedEffort;
    final approval = state.approvalMode;
    final sandbox = state.sandbox;
    final originalRows = state.timeline;
    bool onSource() =>
        _isCurrentSessionNavigation(key, navigation, source.id) &&
        state.screen == AppScreen.work;
    void checkCurrent() {
      if (!onSource() ||
          !_agents.isCurrentGeneration(key, generation) ||
          _agents.remoteGeneration(key) != remote ||
          !_repairSourceReady ||
          state.selectedModel != selected ||
          state.selectedEffort != effort ||
          state.approvalMode != approval ||
          state.sandbox != sandbox ||
          state.timeline != originalRows) {
        throw const _RepairFailure('会话或连接已变化，请核对原对话后再修复');
      }
    }

    if (!_beginThreadMutation(key, source.id)) return;
    var creating = false;
    try {
      final header = await _agents.readThread(
        key,
        source.id,
        externallyOwned: false,
      );
      checkCurrent();
      if (header.thread.id != source.id ||
          _threadIsRunning(header.thread) ||
          header.thread.isExternallyOwned) {
        throw const _RepairFailure('原对话状态已变化，请重新打开后再修复');
      }
      final cwd = header.thread.cwd.isEmpty ? source.cwd : header.thread.cwd;
      if (cwd.trim().isEmpty ||
          cwd.endsWith(codexTextTruncationMarker) ||
          (source.cwd.isNotEmpty && cwd != source.cwd)) {
        throw const _RepairFailure('无法确认原工作目录，已取消修复');
      }
      final context = await _readRepairContext(key, header, checkCurrent);
      checkCurrent();
      final model = _modelForRequest(key, selected, null);
      creating = true;
      final target = await _agents.createRepairedThread(
        key,
        sourceThreadId: source.id,
        cwd: cwd,
        messages: context.messages,
        model: model,
        approvalMode: approval,
        sandbox: sandbox,
      );
      checkCurrent();
      var thread = target.thread;
      if (thread.id.trim().isEmpty ||
          thread.id == source.id ||
          _threadIsRunning(thread) ||
          thread.isExternallyOwned ||
          target.timeline.isNotEmpty) {
        throw const _RepairFailure('无法确认新对话状态，已保留原对话');
      }
      final title = source.title.trim().isEmpty
          ? '修复的对话'
          : '${String.fromCharCodes(source.title.trim().runes.take(80))}（修复）';
      var named = false;
      try {
        await _agents.setThreadName(key, threadId: thread.id, name: title);
        thread = thread.copyWith(title: title);
        named = true;
      } catch (_) {
        // Renaming is cosmetic. Never retry a successful import.
      }
      checkCurrent();
      _flushPendingDraft();
      _cacheActiveThreadSession(key, expectedThreadId: source.id);
      _clearSubAgentNavigation(key);
      _threadTotals.remove(key);
      _lastReturnRefresh.remove(key);
      final lists = _replaceLaneThread(state.agentThreadLists, key, thread);
      final notice = [
        if (context.messages.isNotEmpty)
          '已将${context.limited ? '最近' : ''} ${context.messages.length} 条文字消息作为背景。旧消息仍可在原对话查看。'
        else
          '已在原工作目录新建对话，没有可迁移的历史文字。',
        if (context.draft.isNotEmpty) '上次失败的提问已填入输入框，请核对后发送。',
        if (context.attachments) '如需图片或文件，请重新添加。',
        if (!named) '新对话未能自动命名，可手动重命名。',
        '发送第一条消息后，新对话才会保存在服务器列表中。',
      ].join('\n');
      final timeline = [
        TimelineEntry(
          id: 'repair-${thread.id}',
          kind: TimelineKind.notice,
          text: notice,
        ),
      ];
      state = state.copyWith(threads: lists[key]!, agentThreadLists: lists);
      _showThreadSnapshot(
        key,
        AgentSession(thread: thread, timeline: timeline),
        loading: false,
        activeGoal: null,
      );
      if (model != null) selectThreadModel(model, effort: effort);
      if (context.draft.isNotEmpty) setComposerDraft(context.draft);
      _cacheActiveThreadSession(key, expectedThreadId: thread.id);
    } catch (error) {
      if (!onSource()) return;
      // RPC messages can contain raw history. Keep failures local and do not
      // fall back to a fork, a rollback or a model request.
      final reason = switch (error) {
        _RepairFailure(:final message) => message,
        UnsupportedError() ||
        CodexRpcException(code: -32601) => '当前 Codex 版本不支持导入文字历史，请升级后重试',
        _ when creating => '未能确认新对话已导入历史，原对话保持不变',
        _ => '读取历史失败，请检查服务器连接后重试',
      };
      state = state.copyWith(error: reason);
    } finally {
      if (onSource()) {
        _finishThreadMutation(key, source.id);
      } else {
        _threadMutationLanes.remove(key);
      }
    }
  }

  // Fetch the authoritative recent tail independently of the visible scroll
  // window. A mobile page can start partway through a turn and contain only
  // tools. Never feed the provider a deferred preview or hidden response.
  Future<_RepairContext> _readRepairContext(
    AgentConnectionKey key,
    AgentSession header,
    void Function() checkCurrent,
  ) async {
    final source = header.thread;
    final restricted = <(String, String)>{
      for (final row in state.timeline.where(isCodexRestrictedAnswer))
        (row.turnId, row.id),
    };
    final seen = <(String, String)>{};
    final pending = <({bool assistant, String text, (String, String) id})>[];
    final cursors = <String>{};
    var chars = 0;
    var limited = false;
    var hasAttachments = false;
    var detailsCount = 0;
    var page = AgentTurnsPage(
      timeline: header.timeline,
      itemsView: header.itemsView,
      nextCursor: header.nextTurnsCursor,
      possiblyClipped: header.possiblyClipped,
    );
    final latest = header.timeline.reversed
        .where((e) => e.turnId.isNotEmpty)
        .firstOrNull;
    final failedId =
        latest != null &&
            (latest.turnStatus == 'failed' ||
                (latest.turnStatus.isEmpty &&
                    state.timeline.any(
                      (e) => e.turnId == latest.turnId && isCodexFailure(e),
                    )))
        ? latest.turnId
        : null;
    var draft = '';
    var foundFailedInput = false;
    pages:
    while (true) {
      if (page.itemsView != 'items' && page.itemsView != 'full') {
        throw const _RepairFailure('服务器仅返回了历史摘要，无法确认原始消息');
      }
      for (var row in page.timeline.reversed) {
        if (row.kind != TimelineKind.userMessage &&
            row.kind != TimelineKind.agentMessage) {
          continue;
        }
        final id = (
          row.turnId,
          row.detailsItemId.isEmpty ? row.id : row.detailsItemId,
        );
        if (isCodexRestrictedAnswer(row)) restricted.add(id);
        if (id.$2.isEmpty ||
            !seen.add(id) ||
            restricted.contains(id) ||
            restricted.contains((row.turnId, row.id))) {
          continue;
        }
        if (pending.length == repairMaxMessages ||
            chars == repairMaxTextChars) {
          limited = true;
          break pages;
        }
        if (row.detailsItemId.isNotEmpty) {
          if (++detailsCount > 16) {
            limited = true;
            break pages;
          }
          final details = await _agents.readHistoryItem(
            key,
            threadId: source.id,
            turnId: row.turnId,
            itemId: row.detailsItemId,
          );
          checkCurrent();
          final exact = details.timeline
              .where(
                (e) =>
                    e.turnId == id.$1 &&
                    e.id == id.$2 &&
                    e.kind == row.kind &&
                    e.detailsItemId.isEmpty,
              )
              .singleOrNull;
          if (details.notifications.isNotEmpty ||
              exact == null ||
              details.possiblyClipped) {
            throw const _RepairFailure('未能核对消息正文，原对话保持不变');
          }
          row = exact;
          if (isCodexRestrictedAnswer(row)) continue;
        }
        hasAttachments |= row.attachments.isNotEmpty;
        final visible = normalizeTimelineEntriesForDisplay([row]).firstOrNull;
        if (visible == null) continue;
        final text = visible.text;
        if (text.endsWith(codexTextTruncationMarker)) {
          limited = true;
          break pages;
        }
        if (row.kind == TimelineKind.userMessage &&
            row.turnId == failedId &&
            !foundFailedInput) {
          foundFailedInput = true;
          draft = text;
          continue;
        }
        if (text.trim().isEmpty) continue;
        if (chars + text.length > repairMaxTextChars) {
          limited = true;
          break pages;
        }
        pending.add((
          assistant: row.kind == TimelineKind.agentMessage,
          text: text,
          id: id,
        ));
        chars += text.length;
      }
      final cursor = page.nextCursor;
      if (page.possiblyClipped || (cursor != null && cursors.length >= 11)) {
        limited = true;
        break;
      }
      if (cursor == null) break;
      if (cursor.isEmpty || !cursors.add(cursor)) {
        throw const _RepairFailure('历史分页异常，请重新打开原对话后再试');
      }
      page = await _agents.loadOlderTurns(
        key,
        threadId: source.id,
        cursor: cursor,
      );
      checkCurrent();
    }
    final messages = [
      for (final row in pending.reversed)
        if (!restricted.contains(row.id))
          (assistant: row.assistant, text: row.text),
    ];
    if (messages.isEmpty && draft.trim().isEmpty) {
      throw _RepairFailure(limited ? '最近消息过长，未能取得完整的对话文字' : '没有可用于修复的文字消息');
    }
    return (
      messages: messages,
      draft: draft,
      limited: limited,
      attachments: hasAttachments,
    );
  }
}
