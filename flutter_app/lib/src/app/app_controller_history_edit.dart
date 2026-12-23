part of 'app_controller.dart';

extension _HistoryMessageEditing on AppController {
  bool _editableHistoryEntry(TimelineEntry entry) {
    final profileId = state.selectedProfileId;
    if (profileId == null ||
        state.screen != AppScreen.work ||
        state.activeAgent != AgentKind.codex ||
        state.activeThread == null ||
        state.isThreadReadOnly ||
        state.loading ||
        state.running ||
        state.activeTurnId != null ||
        state.messageSending ||
        state.queuedMessages.isNotEmpty ||
        state.approval != null ||
        state.approvalQueue.isNotEmpty ||
        state.attachmentUploading ||
        state.olderTurnsLoading ||
        entry.kind != TimelineKind.userMessage ||
        entry.id.isEmpty ||
        entry.id.startsWith('local-user-') ||
        entry.turnId.isEmpty ||
        entry.detailsItemId.isNotEmpty ||
        entry.text.endsWith(codexTextTruncationMarker) ||
        (entry.text.trim().isEmpty && entry.attachments.isEmpty) ||
        entry.attachments.any((a) => a.remotePath.trim().isEmpty)) {
      return false;
    }
    final key = AgentConnectionKey(
      profileId: profileId,
      agent: AgentKind.codex,
    );
    if (!_isHostAndAgentConnected(key) || !_agents.supportsRevertAtTurn(key)) {
      return false;
    }
    _indexTurnActions();
    return _firstUserMessages[entry.turnId] == entry &&
        parseAsyncQuestionReplies(entry.text).isEmpty;
  }

  /// The native edit boundary is a whole turn, not a row index. A partial
  /// mobile page may start with a steer, so verify the first item remotely.
  Future<bool> _editHistoryMessage(TimelineEntry entry, String text) async {
    final content = text.trimRight();
    if (!mounted || content.trim().isEmpty || !canEditUserMessage(entry)) {
      return false;
    }
    final thread = state.activeThread!;
    final key = AgentConnectionKey(
      profileId: state.selectedProfileId!,
      agent: AgentKind.codex,
    );
    final profile = state.profiles.firstWhereOrNull(
      (p) => p.id == key.profileId,
    );
    if (profile == null) return false;
    final lease = _connections.connectedLease(profile);
    if (lease == null) return false;
    final navigation = _sessionNavigationGenerations[key] ?? 0;
    final generation = _agents.generation(key);
    final remote = _agents.remoteGeneration(key);
    final storageKey = threadPreferenceKey(profile.id, key.agent, thread.id);
    bool onSource() =>
        _isCurrentSessionNavigation(key, navigation, thread.id) &&
        state.screen == AppScreen.work;
    bool current() =>
        onSource() &&
        _connections.isLeaseCurrent(profile, lease) &&
        _agents.isCurrentGeneration(key, generation) &&
        _agents.remoteGeneration(key) == remote &&
        _editableHistoryEntry(entry);
    final queued = _messageQueues.values.expand((queue) => queue.items);
    if (queued.length >= _maxQueuedMessagesTotal ||
        queued.fold<int>(
              content.length,
              (size, e) => size + e.message.text.length,
            ) >
            _maxQueuedTextChars) {
      state = state.copyWith(error: '待发送队列或消息过长，请先处理已有消息或缩短正文');
      return false;
    }
    if (_historyEdits.contains(storageKey) ||
        _messageQueues.containsKey(storageKey) ||
        !_beginThreadMutation(key, thread.id)) {
      return false;
    }
    _historyEdits.add(storageKey);
    var reverted = false;
    try {
      final original = await _agents.firstUserMessageAtTurn(
        key,
        threadId: thread.id,
        turnId: entry.turnId,
      );
      if (!current()) return false;
      if (original.id != entry.id ||
          original.text != entry.text ||
          original.attachments.length != entry.attachments.length) {
        throw StateError('仅能编辑每回合的首条原始消息，请重新打开对话核对');
      }
      final attachments = <PendingAttachment>[];
      for (var i = 0; i < original.attachments.length; i++) {
        final file = original.attachments[i];
        final visible = entry.attachments[i];
        if (file.remotePath != visible.remotePath ||
            file.mimeType.startsWith('image/') !=
                visible.mimeType.startsWith('image/')) {
          throw StateError('原消息附件已变化，请重新打开对话核对');
        }
        attachments.add(
          PendingAttachment(
            name: file.name,
            remotePath: file.remotePath,
            mimeType: file.mimeType,
          ),
        );
      }
      if (attachments.isNotEmpty) {
        final host = lease.client;
        if (host is! RemoteServerAttachmentCheckClient) {
          throw StateError('当前连接不能确认原附件是否可用，已保留原对话');
        }
        await (host as RemoteServerAttachmentCheckClient)
            .checkRemoteAttachments(
              attachments.map((a) => a.remotePath).toList(growable: false),
            );
        if (!current()) return false;
      }
      final index = state.timeline.indexWhere((e) => e.turnId == entry.turnId);
      if (index < 0) return false;
      final prefix = state.timeline.take(index).toList(growable: false);
      final cursor = state.olderTurnsCursor;
      final replacement = _QueuedMessageEntry(
        QueuedMessage(
          id: 'edited-${DateTime.now().microsecondsSinceEpoch}-${_queuedMessageSequence++}',
          text: content,
          attachments: attachments,
        ),
        _messageSettings(),
        restoreComposer: true,
        visibleInQueue: false,
      );
      final updated = await _agents.revertAtTurn(
        key,
        threadId: thread.id,
        turnId: entry.turnId,
      );
      reverted = true;
      if (!mounted) return true;
      _threadCaches[key]?.remove(thread.id);
      _removeStoredThread(key, thread);
      _invalidateThreadTitles((lane) => lane == key, threadId: thread.id);
      unawaited(
        _persist(
          (stored) => stored.copyWith(
            completedTurnTimings: _withoutMapKey(
              stored.completedTurnTimings,
              storageKey,
            ),
          ),
        ),
      );

      // Revert returns metadata with empty turns. Cursors may have pointed
      // into the deleted suffix, so renew them before enabling pagination.
      AgentSession? retained;
      if (cursor != null && current()) {
        try {
          final page = await _agents.readThread(
            key,
            thread.id,
            externallyOwned: false,
          );
          if (page.thread.id == thread.id) retained = page;
        } catch (_) {
          // The mutation already succeeded. Keep the verified local prefix
          // and let the next open acquire new cursors. Never repeat a revert.
        }
      }
      if (!mounted ||
          !state.profiles.any(
            (p) => p.id == profile.id && p.hasSameConnectionIdentity(profile),
          )) {
        return true;
      }
      final canSend =
          current() &&
          !_threadIsRunning(updated) &&
          (retained == null ||
              (!_threadIsRunning(retained.thread) &&
                  !retained.timeline.any(
                    (item) => item.turnId == entry.turnId,
                  )));
      final queue = _ThreadMessageQueue(
        key: key,
        profile: profile,
        thread: updated,
        generation: generation,
        running: false,
        turnId: null,
      );
      if (_messageQueues.containsKey(storageKey)) {
        throw StateError('会话已回退，发送队列已变化，请核对对话');
      }
      _messageQueues[storageKey] = queue;
      queue.items.add(replacement);
      if (!canSend) {
        replacement.visibleInQueue = true;
        _pauseMessageQueue(key, thread.id, '原对话已回退，请核对后手动发送');
      }
      if (onSource()) {
        _olderTurnsRequestId++;
        final lists = _replaceLaneThread(state.agentThreadLists, key, updated);
        // A large retained prefix may span multiple pages. Preserve the
        // loaded rows before the first item on the refreshed page.
        final history = retained == null
            ? ResumedTimelineMerge(timeline: prefix)
            : reconcileResumedTimeline(
                cachedTimeline: prefix,
                cachedNextCursor: prefix.isEmpty ? null : cursor,
                refreshedTimeline: retained.timeline,
                refreshedNextCursor: retained.nextTurnsCursor,
                refreshedTurnIds: retained.turnIds,
                refreshedItemsView: retained.itemsView,
              );
        state = state.copyWith(
          activeThread: updated,
          agentThreadLists: lists,
          threads: lists[key]!,
          timeline: history.timeline,
          olderTurnsCursor: history.nextCursor,
          olderTurnsLoading: false,
          aggregateDiff: '',
          turnTiming: null,
          tokenUsage: null,
          error: queue.pauseReason,
        );
        _cacheActiveThreadSession(key, expectedThreadId: thread.id);
      }
      if (canSend) {
        await _dispatchQueuedMessage(queue, replacement, steer: false);
        if (onSource() && replacement.message.error != null) {
          state = state.copyWith(error: '已清除后续对话，重发未获确认。修改内容已保留，请核对对话后重试。');
        }
      }
      return true;
    } catch (error) {
      if (onSource()) _setThreadMutationError(key, thread.id, error, '编辑消息失败');
      return reverted;
    } finally {
      _historyEdits.remove(storageKey);
      if (onSource()) {
        _finishThreadMutation(key, thread.id);
      } else {
        _threadMutationLanes.remove(key);
      }
    }
  }
}
