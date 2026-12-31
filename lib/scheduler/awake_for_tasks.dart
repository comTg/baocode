import 'dart:async';

import '../platform/stay_awake.dart';
import '../workspace/workspace.dart';

/// Has the computer stay awake while a scheduled task is at work, for it not
/// to be cut short with no one there; not while one waits on the user, nor
/// for ever for one that hangs ([atMost]).
class AwakeForTasks {
  AwakeForTasks(
    this.workspace,
    this._awake, {
    this.atMost = const Duration(hours: 6),
  }) {
    workspace.addListener(_look);
  }

  final Workspace workspace;
  final StayAwake _awake;
  final Duration atMost;

  /// The conversations tasks were sent to, each till the turn it began is
  /// over: where its turns stood before it.
  final Map<AgentThread, int> _followed = Map.identity();

  /// Since tasks were last none at work: whether it is kept awake, or was
  /// for [atMost].
  bool _working = false;
  Timer? _limit;

  /// A task was sent to [thread], whose last turn before had ended at
  /// [from] ([ChatSession.lastTurnEndSeq]).
  void follow(AgentThread thread, {required int from}) {
    _followed[thread] = from;
    _look();
  }

  void _look() {
    if (_followed.isEmpty) return;
    final listed = workspace.threads.toSet();
    _followed.removeWhere(
      (thread, from) =>
          !listed.contains(thread) ||
          !thread.isOpen ||
          thread.session.isDisposed ||
          thread.session.lastTurnEndSeq > from,
    );
    final working = _followed.keys.any(
      (thread) => thread.status != ThreadStatus.needsInput,
    );
    if (working == _working) return;
    _working = working;
    _limit?.cancel();
    if (working) {
      _awake.start();
      _limit = Timer(atMost, _awake.stop);
    } else {
      _awake.stop();
    }
  }

  void dispose() {
    workspace.removeListener(_look);
    _followed.clear();
    _limit?.cancel();
    if (_working) _awake.stop();
    _working = false;
  }
}
