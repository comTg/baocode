part of '../workspace_bridge.dart';

/// A conversation's orchestrator board, shown on a paired computer; and its
/// members' conversations, opened from it.
extension _OrchestratorBoards on WorkspaceBridge {
  Future<Object?> _boardAction(
    String method,
    Map<String, Object?> params,
  ) async {
    if (method == LinkMethods.unwatchBoard) {
      if (params['session'] case final String id) _boards.remove(id)?.dispose();
      return null;
    }
    final thread = _thread(params['session']);
    final id = WorkspaceBridge.idOf(thread);
    if (method == LinkMethods.watchBoard) {
      _boards.remove(id)?.dispose();
      final watch = _boards[id] = _BoardWatch(
        conversation: thread.session,
        sessionOf: _phoneSession,
        emit: (board) =>
            peer.emit(LinkEvents.board, {'session': id, 'board': board}),
      )..setAway(_away);
      return {'board': watch.first()};
    }
    final resume = switch (params['action']) {
      'pause' => false,
      'resume' => true,
      _ => throw const LinkRemoteException('bad', 'Neither pause nor resume'),
    };
    final runtime = thread.session.orchestratorOrNull;
    if (runtime == null) {
      throw const LinkRemoteException(LinkErrors.notFound, 'No board');
    }
    final member = params['member'];
    try {
      switch (member) {
        case null:
          await (resume ? runtime.resumeWorkers() : runtime.pauseWorkers());
        // The coordinator: the conversation itself, stopped from here
        // anyway.
        case final String name
            when name == orchestratorCoordinatorName ||
                runtime.snapshot.members.any((m) => m.name == name):
          await (resume
              ? runtime.resumeMember(name)
              : runtime.pauseMember(name));
        case String():
          throw LinkRemoteException(LinkErrors.notFound, 'No member $member');
        default:
          throw const LinkRemoteException('bad', 'Not a member');
      }
    } on OrchestratorGateException catch (error) {
      throw LinkRemoteException('bad', error.message);
    }
    return null;
  }

  /// Boards follow their conversations read anew, and go with those no
  /// longer listed.
  void _refollowBoards() {
    for (final MapEntry(key: id, value: watch) in [..._boards.entries]) {
      final AgentThread thread;
      try {
        thread = _thread(id);
      } on LinkRemoteException {
        _boards.remove(id)?.dispose();
        continue;
      }
      if (thread.isOpen) watch.follow(thread.session);
    }
  }

  /// Whether the sidebar here lists [thread] to another computer.
  bool _isListed(AgentThread thread) =>
      !thread.archived &&
      workspace.sidebarProjects.contains(thread.project) &&
      workspace.listsInSidebar(thread);

  /// Whether [thread] is a member, kept off the sidebar, of an orchestration
  /// whose coordinator is listed.
  bool _isListedMember(AgentThread thread) {
    if (!workspace.isOrchestratorWorkerThread(thread)) return false;
    final parent =
        workspace.orchestratorParentSessionIdOfThread(thread) ??
        OrchestratorRuntimeRegistry.coordinatorSessionIdForWorker(thread.id);
    if (parent == null) return false;
    return workspace.threads.any(
      (other) =>
          !identical(other, thread) &&
          (other.id == parent ||
              WorkspaceBridge.idOf(other) == parent ||
              other.isOpen && other.session.sessionId == parent) &&
          _isListed(other),
    );
  }

  /// The thread of the member whose conversation is [id], made where its
  /// board has it and none is open, as a click on it here does.
  AgentThread? _restoreMember(String id) {
    for (final coordinator in [...workspace.threads]) {
      if (!coordinator.isOpen || !_isListed(coordinator)) continue;
      final runtime = coordinator.session.orchestratorOrNull;
      if (runtime == null) continue;
      for (final member in runtime.snapshot.members) {
        if (member.adopted || member.sessionId != id) continue;
        final path = member.projectPath ?? runtime.cwd;
        if (path == null) return null;
        return workspace.ensureOrchestratorWorkerThread(
          workspace.projectAt(path),
          sessionId: id,
          title: member.name,
          kernel: SessionTools.kernelNamed(workspace, member.agent),
          model: member.model,
          effort: member.effort,
          cwd: member.worktreePath ?? runtime.cwd,
          parentSessionId:
              runtime.sessionId ?? WorkspaceBridge.idOf(coordinator),
        );
      }
    }
    return null;
  }
}

/// A board watched ([LinkMethods.watchBoard]): what changed of it sent, no
/// sooner than [_every] after a change, its posts only as they are new.
class _BoardWatch {
  _BoardWatch({
    required ChatSession conversation,
    required this.sessionOf,
    required this.emit,
  }) : _conversation = conversation {
    conversation.addListener(_changed);
    _attach();
  }

  static const _every = Duration(milliseconds: 300);

  /// Between the parts of a long board.
  static const _next = Duration(milliseconds: 30);

  /// About the most characters of posts in one message.
  static const _batch = 512 * 1024;

  /// A conversation's id as the other end knows it.
  final String Function(String id) sessionOf;
  final Future<void> Function(Map<String, Object?> board) emit;

  /// Tells this watch's updates from an earlier one's.
  final _epoch = encodeKey(randomBytes(12));
  int _revision = 0;

  ChatSession _conversation;
  OrchestratorRuntime? _runtime;
  Timer? _timer;
  bool _sending = false;
  bool _dirty = false;
  bool _away = false;
  bool _disposed = false;

  /// How many posts the other end has, and the last of them.
  int _sent = 0;
  OrchestratorBoardMessage? _last;

  /// The rest of the board as last sent, as JSON.
  String? _stateSent;

  void follow(ChatSession conversation) {
    if (_disposed || identical(conversation, _conversation)) return;
    _conversation.removeListener(_changed);
    _conversation = conversation..addListener(_changed);
    _changed();
  }

  /// The board's, which tells of its members' every step; the
  /// conversation's only of its turns. Made after the watch, maybe.
  void _attach() {
    final runtime = _conversation.orchestratorOrNull;
    if (identical(runtime, _runtime)) return;
    _runtime?.removeListener(_changed);
    _runtime = runtime?..addListener(_changed);
  }

  void _changed() {
    if (_disposed) return;
    _attach();
    if (_away || _sending) {
      _dirty = true;
      return;
    }
    _timer ??= Timer(_every, _flush);
  }

  void setAway(bool away) {
    if (_disposed || _away == away) return;
    _away = away;
    if (away) {
      if (_timer != null) {
        _timer?.cancel();
        _timer = null;
        _dirty = true;
      }
    } else if (_dirty) {
      _dirty = false;
      _changed();
    }
  }

  /// The whole board, or its first part, the rest following.
  Map<String, Object?> first() {
    final (:board, :more) = _take()!;
    if (more) _follows();
    return board;
  }

  void _follows() {
    if (_away) {
      _dirty = true;
    } else {
      _timer ??= Timer(_next, _flush);
    }
  }

  void _flush() {
    _timer = null;
    if (_disposed || _away || _sending) return;
    final taken = _take();
    if (taken == null) return;
    _sending = true;
    unawaited(
      emit(taken.board).catchError((Object _) {}).whenComplete(() {
        _sending = false;
        if (_disposed) return;
        if (taken.more) {
          _follows();
        } else if (_dirty) {
          _dirty = false;
          _changed();
        }
      }),
    );
  }

  /// What the other end does not have yet; null when nothing.
  ({Map<String, Object?> board, bool more})? _take() {
    final runtime = _runtime;
    final snapshot = runtime?.snapshot ?? OrchestratorSnapshot.empty;
    final posts = snapshot.messages;
    var start = _sent;
    // Its log read anew: all of it again.
    final anew = start > posts.length || start > 0 && posts[start - 1] != _last;
    if (anew) start = 0;
    var end = start;
    var size = 0;
    while (end < posts.length) {
      size += math.min(posts[end].text.length, OrchestratorBoardCodec.maxText);
      if (size > _batch && end > start) break;
      end++;
    }
    final defaults = runtime?.coordinatorDefaults;
    final state = <String, Object?>{
      'structure': runtime?.structureRevision ?? 0,
      'enabled': runtime?.isEnabled ?? false,
      'working': runtime?.isCoordinatorWorking ?? false,
      if (defaults != null)
        'coordinator': {
          'agent': defaults.agentId,
          'model': defaults.modelId,
          'effort': defaults.effort,
        },
      'snapshot': OrchestratorBoardCodec.snapshot(
        snapshot,
        sessionOf: sessionOf,
      ),
    };
    final encoded = jsonEncode(state);
    if (!anew && end == start && encoded == _stateSent) return null;
    _stateSent = encoded;
    _sent = end;
    _last = end == 0 ? null : posts[end - 1];
    return (
      board: {
        'epoch': _epoch,
        'revision': ++_revision,
        'start': start,
        'messages': [
          for (var i = start; i < end; i++)
            OrchestratorBoardCodec.message(posts[i]),
        ],
        ...state,
      },
      more: end < posts.length,
    );
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _conversation.removeListener(_changed);
    _runtime?.removeListener(_changed);
  }
}
