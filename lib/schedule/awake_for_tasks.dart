import 'dart:async';

import '../platform/stay_awake.dart';
import 'task_scheduler.dart';

/// Has the computer stay awake while a scheduled task is at work, for it not
/// to be cut short with no one there; not while one waits on the user, nor
/// for ever for one that hangs ([atMost]).
class AwakeForTasks {
  AwakeForTasks(
    this.tasks,
    this._awake, {
    this.atMost = const Duration(hours: 6),
  }) {
    tasks.addListener(_look);
    _look();
  }

  final TaskScheduler tasks;
  final StayAwake _awake;
  final Duration atMost;

  /// Since tasks were last none at work: whether it is kept awake, or was
  /// for [atMost].
  bool _working = false;
  Timer? _limit;

  void _look() {
    final working = tasks.working;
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
    tasks.removeListener(_look);
    _limit?.cancel();
    if (_working) _awake.stop();
  }
}
