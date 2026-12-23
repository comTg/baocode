import 'dart:async';

import 'package:flutter/foundation.dart';

import '../workspace/preference_store.dart';
import 'scheduled_task.dart';
import 'task_lock.dart';

/// Tells how a run goes on, from its start to its end.
typedef TaskReport = void Function(
  TaskRunState state, {
  String? session,
  TaskWorktree? worktree,
  TaskReason? reason,
  String? detail,
});

/// Has an agent do what a task says (the workspace's: see task_runner.dart).
abstract interface class TaskRunner {
  /// Sends [task]'s prompt for [run]: done once it is sent, what becomes of
  /// it told to [report]. [TaskNotStarted] when it could not be.
  Future<void> start(ScheduledTask task, TaskRun run, TaskReport report);
}

/// A task's prompt was not sent.
class TaskNotStarted implements Exception {
  const TaskNotStarted(
    this.reason, {
    this.detail,
    this.again = false,
    this.state = TaskRunState.failed,
  });

  final TaskReason reason;
  final String? detail;

  /// Whether it may well be a little later (its host away, say).
  final bool again;

  /// How the run ends: failed, or skipped.
  final TaskRunState state;

  @override
  String toString() => 'TaskNotStarted(${reason.name}, $detail)';
}

/// The user's scheduled tasks (docs/scheduled-tasks.md): each run at its
/// times while the app is, by [runner]. Kept between runs of the app.
///
/// A time that comes is taken up at most once: the task's next time is
/// kept before its prompt is sent, so a crash in between lets a run go by
/// rather than do it twice.
class TaskScheduler extends ChangeNotifier {
  TaskScheduler({
    required this._store,
    TaskLock? lock,
    this.retryAfter = const Duration(minutes: 1),
    this.attempts = 5,
    this.atOnce = 3,
    DateTime Function()? clock,
  }) : _lock = lock ?? const NoTaskLock(),
       _clock = clock ?? DateTime.now;

  /// The app's; none until main() makes it, nor on the web.
  static TaskScheduler? current;

  /// Where the app keeps them, in its state folder, and what the copy of
  /// the app that runs them holds.
  static const fileName = 'scheduled_tasks.json';
  static const lockName = 'scheduled_tasks.lock';

  /// How long a time gone by is made up for.
  static const makeUpFor = Duration(days: 7);

  /// The most runs of a task kept.
  static const maxRuns = 50;

  static const _recheck = Duration(minutes: 1);

  final PreferenceStore _store;
  final TaskLock _lock;
  final DateTime Function() _clock;

  /// How long before a run that could not start is tried again, and how
  /// many times in all.
  final Duration retryAfter;
  final int attempts;

  /// The most runs at work at once.
  final int atOnce;

  /// Told of a run that failed with no conversation to show it in.
  void Function(ScheduledTask task, TaskRun run)? onFailed;

  TaskRunner? _runner;

  /// None till the workspace has listed its conversations.
  set runner(TaskRunner? runner) {
    _runner = runner;
    _look();
  }

  final List<ScheduledTask> _tasks = [];
  List<ScheduledTask> get tasks => List.unmodifiable(_tasks);

  ScheduledTask? operator [](String id) =>
      _tasks.where((task) => task.id == id).firstOrNull;

  /// How many are to run while this copy of the app does.
  int get waiting =>
      _leading ? _tasks.where((task) => task.nextAt != null).length : 0;

  /// Whether a run is at work here, and not waiting on the user.
  bool get working =>
      _leading &&
      _tasks.any(
        (task) => switch (task.activeRun?.state) {
          TaskRunState.starting || TaskRunState.running => true,
          _ => false,
        },
      );

  /// Whether this copy of the app is the one that runs them; another on
  /// the same data folder does otherwise, and they are its to change.
  bool get leading => _leading;
  bool _leading = false;

  /// The runs being started, and those to be tried again.
  final Set<String> _starting = {};
  final Set<Timer> _retries = {};

  Timer? _timer;

  /// When what is due was last looked for.
  DateTime? _looked;
  bool _looking = false;
  bool _lookAgain = false;
  bool _disposed = false;
  int _lastId = 0;
  Duration? _zone;

  // --- Kept ----------------------------------------------------------------

  /// Reads those kept, and runs them from now on; done once they are read,
  /// however often it is called.
  Future<void> load() => _loading ??= () async {
    await _read();
    await _look();
  }();
  Future<void>? _loading;

  Future<void> _read() async {
    final kept = await _store.read();
    if (_disposed) return;
    _tasks
      ..clear()
      ..addAll([
        for (final json in switch (kept['tasks']) {
          final List<Object?> list => list,
          _ => const <Object?>[],
        })
          ?ScheduledTask.fromJson(json),
      ]);
    notifyListeners();
  }

  /// This copy of the app's to run from now on: those running as the one
  /// before quit no longer do.
  void _lead() {
    _leading = true;
    for (final task in [..._tasks]) {
      if (task.activeRun == null) continue;
      _replace(
        task.copyWith(
          runs: [
            for (final run in task.runs)
              run.state.active
                  ? run.to(TaskRunState.stopped, reason: TaskReason.quit)
                  : run,
          ],
        ),
      );
    }
    notifyListeners();
  }

  Future<void> _write() => _store.write({
    'tasks': [for (final task in _tasks) task.toJson()],
  });

  void _save() => unawaited(
    _write().catchError((Object error) {
      debugPrint('Scheduled tasks not kept: $error');
    }),
  );

  void _replace(ScheduledTask task) {
    final at = _tasks.indexWhere((other) => other.id == task.id);
    if (at >= 0) _tasks[at] = task;
  }

  void _changed() {
    if (_disposed) return;
    _save();
    notifyListeners();
    unawaited(_look());
  }

  // --- The user's ------------------------------------------------------------

  /// An id no task nor run has.
  String newId() {
    final now = _clock().microsecondsSinceEpoch;
    _lastId = now > _lastId ? now : _lastId + 1;
    return _lastId.toRadixString(36);
  }

  /// Keeps [task], new or changed: its runs stay as they are, its next
  /// time as it now says.
  void put(ScheduledTask task) {
    if (!_leading) return;
    final had = this[task.id];
    final keeps = had != null && had.enabled && had.time == task.time;
    final next = !task.enabled
        ? null
        : keeps
        ? had.nextAt
        : task.time.next(_clock());
    final kept = task.copyWith(
      enabled: next != null,
      nextAt: () => next,
      runs: had?.runs ?? const [],
    );
    had == null ? _tasks.add(kept) : _replace(kept);
    _changed();
  }

  /// Takes [tasks] on as they are, their next times too (one gone by is
  /// made up for); whether they are kept.
  Future<bool> adopt(List<ScheduledTask> tasks) async {
    if (!_leading || _disposed) return false;
    _tasks.addAll(tasks);
    try {
      await _write();
    } on Object catch (error) {
      debugPrint('Scheduled tasks not taken on: $error');
      final ids = {for (final task in tasks) task.id};
      _tasks.removeWhere((task) => ids.contains(task.id));
      return false;
    }
    if (_disposed) return true;
    notifyListeners();
    unawaited(_look());
    return true;
  }

  /// Turns the task on or off; on, from its next time. One with none left
  /// stays off.
  void setEnabled(String id, bool enabled) {
    final task = this[id];
    if (task == null || task.enabled == enabled) return;
    put(task.copyWith(enabled: enabled));
  }

  /// Forgets the task; the conversations it started stay.
  void remove(String id) {
    if (!_leading) return;
    _tasks.removeWhere((task) => task.id == id);
    _changed();
  }

  /// Runs the task now, its times left as they are; not while a run of it
  /// is under way.
  Future<void> runNow(String id) async {
    final task = this[id];
    if (!_leading || _runner == null) return;
    if (task == null || task.activeRun != null) return;
    final now = _clock();
    await _takeUp(task, planned: now, now: now, next: task.nextAt);
  }

  // --- The clock ---------------------------------------------------------------

  /// Takes up what is due, and times the next look.
  Future<void> _look() async {
    if (_disposed) return;
    if (_looking) {
      _lookAgain = true;
      return;
    }
    _looking = true;
    try {
      do {
        _lookAgain = false;
        await _takeDue();
      } while (_lookAgain && !_disposed);
    } finally {
      _looking = false;
      _arm();
    }
  }

  Future<void> _takeDue() async {
    if (!_leading) {
      final leads = await _lock.acquire();
      if (_disposed || !leads) return;
      // As the copy that ran them until now left them.
      await _read();
      if (_disposed) return;
      _lead();
    }
    if (_runner == null) return;
    _followZone();
    final looked = _looked = _clock();
    final due = [
      for (final task in _tasks)
        if (_due(task, looked)) task,
    ]..sort((a, b) => a.nextAt!.compareTo(b.nextAt!));
    for (final ScheduledTask(:id) in due) {
      final task = this[id];
      final now = _clock();
      if (task == null || !_due(task, now)) continue;
      final planned = task.time.latest(
        task.nextAt!,
        now,
        since: now.subtract(makeUpFor),
      );
      final next = task.time.following(planned, now);
      final reason = now.difference(planned) > makeUpFor
          ? TaskReason.missed
          : switch (task.activeRun?.state) {
              null => null,
              TaskRunState.waiting => TaskReason.waiting,
              _ => TaskReason.busy,
            };
      if (reason != null) {
        _skip(task, planned: planned, now: now, next: next, reason: reason);
        continue;
      }
      if (_atWork >= atOnce) continue;
      await _takeUp(task, planned: planned, now: now, next: next);
      if (_disposed) return;
    }
  }

  static bool _due(ScheduledTask task, DateTime now) => switch (task.nextAt) {
    final at? => !at.isAfter(now),
    null => false,
  };

  /// The runs at work: one waiting on the user, or to be tried again,
  /// holds up no other.
  int get _atWork =>
      _starting.length +
      _tasks
          .where(
            (task) => switch (task.activeRun) {
              final run? =>
                run.state == TaskRunState.running &&
                    !_starting.contains(run.id),
              null => false,
            },
          )
          .length;

  /// The computer in another time zone than when their next times were
  /// worked out: at the same time of day there.
  void _followZone() {
    final now = _clock();
    final zone = now.timeZoneOffset;
    final was = _zone;
    _zone = zone;
    if (was == zone) return;
    var changed = false;
    for (final task in [..._tasks]) {
      final at = task.nextAt;
      if (at == null || !at.isAfter(now)) continue;
      final last = task.runs.firstOrNull?.planned;
      final next = task.time.following(last ?? now, now);
      if (next == null || next.isAtSameMomentAs(at)) continue;
      _replace(task.copyWith(nextAt: () => next));
      changed = true;
    }
    if (!changed) return;
    _save();
    notifyListeners();
  }

  void _skip(
    ScheduledTask task, {
    required DateTime planned,
    required DateTime now,
    required DateTime? next,
    required TaskReason reason,
  }) {
    final run = TaskRun(
      id: newId(),
      planned: planned,
      at: now,
      state: TaskRunState.skipped,
      reason: reason,
    );
    // Again and again for one reason (a run that takes long): the last.
    final last = task.runs.firstOrNull;
    final again = last?.state == TaskRunState.skipped && last?.reason == reason;
    _replace(
      task.copyWith(
        enabled: next != null,
        nextAt: () => next,
        runs: _kept([run, ...task.runs.skip(again ? 1 : 0)]),
      ),
    );
    _save();
    notifyListeners();
  }

  /// Keeps that [task]'s time was taken up, then starts its run.
  Future<void> _takeUp(
    ScheduledTask task, {
    required DateTime planned,
    required DateTime now,
    required DateTime? next,
  }) async {
    final run = TaskRun(
      id: newId(),
      planned: planned,
      at: now,
      state: TaskRunState.starting,
    );
    final taken = task.copyWith(
      enabled: next != null,
      nextAt: () => next,
      runs: _kept([run, ...task.runs]),
    );
    _replace(taken);
    try {
      await _write();
    } on Object catch (error) {
      // Not kept, it could run twice: due still, tried at the next look.
      debugPrint('Scheduled task not taken up: $error');
      final now = this[task.id];
      if (_disposed || now == null) return;
      _replace(
        identical(now, taken)
            ? task
            // Changed meanwhile: as it is now, less this run.
            : now.copyWith(
                runs: [
                  for (final other in now.runs)
                    if (other.id != run.id) other,
                ],
              ),
      );
      return;
    }
    if (_disposed) return;
    notifyListeners();
    unawaited(_start(task.id, run, 1));
  }

  static List<TaskRun> _kept(List<TaskRun> runs) =>
      runs.length <= maxRuns ? runs : runs.sublist(0, maxRuns);

  Future<void> _start(String id, TaskRun run, int attempt) async {
    final task = this[id];
    final runner = _runner;
    if (_disposed || task == null) return;
    // Deleted and the like meanwhile: not that run's any more.
    if (task.activeRun?.id != run.id) return;
    TaskNotStarted? failed;
    if (runner == null) {
      failed = const TaskNotStarted(TaskReason.quit);
    } else {
      _starting.add(run.id);
      try {
        await runner.start(
          task,
          run,
          (state, {session, worktree, reason, detail}) => _report(
            id,
            run.id,
            state,
            session: session,
            worktree: worktree,
            reason: reason,
            detail: detail,
          ),
        );
      } on TaskNotStarted catch (error) {
        failed = error;
      } on Object catch (error) {
        failed = TaskNotStarted(TaskReason.error, detail: '$error');
      } finally {
        _starting.remove(run.id);
      }
    }
    if (_disposed) return;
    if (failed != null) {
      if (failed.again && attempt < attempts) {
        late final Timer timer;
        timer = Timer(retryAfter, () {
          _retries.remove(timer);
          unawaited(_start(id, run, attempt + 1));
        });
        _retries.add(timer);
      } else {
        _report(
          id,
          run.id,
          failed.state,
          reason: failed.reason,
          detail: failed.detail,
        );
        final task = this[id];
        final ended = task?.runs.where((r) => r.id == run.id).firstOrNull;
        if (task != null && ended?.state == TaskRunState.failed) {
          onFailed?.call(task, ended!);
        }
      }
    }
    // Room for another, maybe.
    unawaited(_look());
  }

  /// [run]'s of [id]'s, as its runner tells; nothing for one that ended.
  void _report(
    String id,
    String run,
    TaskRunState state, {
    String? session,
    TaskWorktree? worktree,
    TaskReason? reason,
    String? detail,
  }) {
    if (_disposed) return;
    final task = this[id];
    final was = task?.runs.where((other) => other.id == run).firstOrNull;
    if (task == null || was == null || !was.state.active) return;
    if (was.state == state &&
        (session == null || session == was.session) &&
        (worktree == null || worktree == was.worktree)) {
      return;
    }
    _replace(
      task.copyWith(
        runs: [
          for (final other in task.runs)
            other.id == run
                ? other.to(
                    state,
                    session: session,
                    worktree: worktree,
                    reason: reason,
                    detail: detail,
                  )
                : other,
        ],
      ),
    );
    _changed();
  }

  void _arm() {
    _timer?.cancel();
    _timer = null;
    if (_disposed) return;
    if (!_leading) {
      // Another copy's to run: only whether it still does is looked at.
      _timer = Timer(_recheck, _look);
      return;
    }
    if (_runner == null) return;
    final now = _clock();
    // Looked at again a minute on at most: a timer does not count the time
    // the computer slept, the clock does.
    final latest = now.add(_recheck);
    DateTime? next;
    for (final task in _tasks) {
      var at = task.nextAt;
      if (at == null) continue;
      // Due as it was looked for and not taken up, it has to wait (as many
      // at work as may be, the disk full). Come due only since, it has not:
      // a timer is a little early at times.
      if (_looked case final looked? when !at.isAfter(looked)) at = latest;
      if (next == null || at.isBefore(next)) next = at;
    }
    // None to come: looked at again as one is made.
    if (next == null) return;
    final wait = next.isAfter(latest)
        ? _recheck
        : next.isAfter(now)
        ? next.difference(now)
        : Duration.zero;
    _timer = Timer(wait, _look);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    for (final timer in _retries) {
      timer.cancel();
    }
    unawaited(_lock.release());
    super.dispose();
  }
}
