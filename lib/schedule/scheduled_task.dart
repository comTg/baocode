import 'package:flutter/foundation.dart';

import 'task_time.dart';

/// How a run of a task stands.
enum TaskRunState {
  /// Taken up: its conversation is being started.
  starting,
  running,

  /// Stopped on a question only the user can answer.
  waiting,
  done,
  failed,

  /// Not run, its time let go by.
  skipped,

  /// Cut short: stopped by the user, or the app quit.
  stopped;

  /// Whether it is still to end.
  bool get active => this == starting || this == running || this == waiting;
}

/// Why a run was skipped, failed or was cut short.
enum TaskReason {
  /// The run before was still at work.
  busy,

  /// The run before waited on the user.
  waiting,

  /// Its time was more than a week ago.
  missed,

  /// The app quit while it ran.
  quit,
  projectGone,
  sessionGone,

  /// The worktree it was to work in could not be made.
  worktree,

  /// Its agent is not there, or turned off.
  agentGone,
  modelGone,

  /// The project's host could not be reached.
  unreachable,

  /// Anything else, its text in [TaskRun.detail].
  error,
}

/// The worktree a run works in: its folder on the project's host, and the
/// branch made for it.
typedef TaskWorktree = ({String path, String branch});

/// One time a task was due, and what came of it.
@immutable
class TaskRun {
  const TaskRun({
    required this.id,
    required this.planned,
    required this.at,
    required this.state,
    this.session,
    this.worktree,
    this.reason,
    this.detail,
  });

  final String id;

  /// When it was to run, and when it was taken up.
  final DateTime planned;
  final DateTime at;
  final TaskRunState state;

  /// The session of its conversation, once it has one.
  final String? session;
  final TaskWorktree? worktree;
  final TaskReason? reason;
  final String? detail;

  TaskRun to(
    TaskRunState state, {
    String? session,
    TaskWorktree? worktree,
    TaskReason? reason,
    String? detail,
  }) => TaskRun(
    id: id,
    planned: planned,
    at: at,
    state: state,
    session: session ?? this.session,
    worktree: worktree ?? this.worktree,
    reason: reason,
    detail: detail,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'planned': planned.toUtc().toIso8601String(),
    'at': at.toUtc().toIso8601String(),
    'state': state.name,
    'session': ?session,
    if (worktree case (:final path, :final branch))
      'worktree': {'path': path, 'branch': branch},
    'reason': ?reason?.name,
    'detail': ?detail,
  };

  static TaskRun? fromJson(Object? json) {
    if (json is! Map) return null;
    final planned = _time(json['planned']);
    final at = _time(json['at']);
    final state = TaskRunState.values.asNameMap()[json['state']];
    if (planned == null || at == null || state == null) return null;
    return TaskRun(
      id: '${json['id']}',
      planned: planned,
      at: at,
      state: state,
      session: json['session'] as String?,
      worktree: switch (json['worktree']) {
        {'path': final String path, 'branch': final String branch} => (
          path: path,
          branch: branch,
        ),
        _ => null,
      },
      reason: TaskReason.values.asNameMap()[json['reason']],
      detail: json['detail'] as String?,
    );
  }
}

DateTime? _time(Object? json) =>
    json is String ? DateTime.tryParse(json)?.toLocal() : null;

/// A prompt sent to an agent at the times [time] says: in a new
/// conversation each, or in one there is ([session]).
@immutable
class ScheduledTask {
  const ScheduledTask({
    required this.id,
    required this.name,
    required this.prompt,
    required this.time,
    required this.project,
    this.session,
    this.worktree = false,
    this.kernel = 'claude-code',
    this.settings = const {},
    this.enabled = true,
    this.nextAt,
    this.runs = const [],
  });

  final String id;
  final String name;
  final String prompt;
  final TaskTime time;

  /// Where its agent works ([Project.path]).
  final String project;

  /// The conversation it goes on in, on what that is on; null for a new
  /// one each time, on [kernel] and [settings].
  final String? session;

  /// Whether each run works in a worktree of its own, on a new branch: for
  /// a new conversation in a repository.
  final bool worktree;

  /// The agent, by [KernelDescriptor.id].
  final String kernel;

  /// What it starts on (its model, its approvals…), by [KernelChoiceKind]'s
  /// name: the task's own, not the user's for new conversations.
  final Map<String, String> settings;

  final bool enabled;

  /// When it runs next: kept, for a time that went by while the app was
  /// closed to be known. Null while it is off, or has no time to come.
  final DateTime? nextAt;

  /// Its last runs, the newest first.
  final List<TaskRun> runs;

  /// The run not ended yet, if any.
  TaskRun? get activeRun => runs.where((run) => run.state.active).firstOrNull;

  ScheduledTask copyWith({
    String? name,
    String? prompt,
    TaskTime? time,
    String? Function()? session,
    bool? worktree,
    bool? enabled,
    DateTime? Function()? nextAt,
    List<TaskRun>? runs,
  }) => ScheduledTask(
    id: id,
    name: name ?? this.name,
    prompt: prompt ?? this.prompt,
    time: time ?? this.time,
    project: project,
    session: session == null ? this.session : session(),
    worktree: worktree ?? this.worktree,
    kernel: kernel,
    settings: settings,
    enabled: enabled ?? this.enabled,
    nextAt: nextAt == null ? this.nextAt : nextAt(),
    runs: runs ?? this.runs,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'prompt': prompt,
    'time': time.toJson(),
    'project': project,
    'session': ?session,
    if (worktree) 'worktree': true,
    'kernel': kernel,
    'settings': settings,
    'enabled': enabled,
    'nextAt': ?nextAt?.toUtc().toIso8601String(),
    'runs': [for (final run in runs) run.toJson()],
  };

  /// Null for what is not one.
  static ScheduledTask? fromJson(Object? json) {
    if (json is! Map) return null;
    final time = TaskTime.fromJson(json['time']);
    if (time == null) return null;
    final (id, name, prompt, project) = (
      json['id'],
      json['name'],
      json['prompt'],
      json['project'],
    );
    if (id is! String ||
        name is! String ||
        prompt is! String ||
        project is! String) {
      return null;
    }
    return ScheduledTask(
      id: id,
      name: name,
      prompt: prompt,
      time: time,
      project: project,
      session: json['session'] as String?,
      worktree: json['worktree'] == true,
      kernel: json['kernel'] as String? ?? 'claude-code',
      settings: switch (json['settings']) {
        final Map<Object?, Object?> settings => {
          for (final MapEntry(:key, :value) in settings.entries)
            if ((key, value) case (final String key, final String value))
              key: value,
        },
        _ => const {},
      },
      enabled: json['enabled'] != false,
      nextAt: _time(json['nextAt']),
      runs: switch (json['runs']) {
        final List<Object?> runs => [
          for (final run in runs) ?TaskRun.fromJson(run),
        ],
        _ => const [],
      },
    );
  }
}
