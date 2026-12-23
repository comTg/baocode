// The desktop's scheduled tasks (see LinkMethods.schedules and the others
// of theirs): a prompt it sends an agent at a time, or again and again.

/// A scheduled task, as the phone lists it.
class LinkSchedule {
  const LinkSchedule({
    required this.id,
    required this.name,
    this.prompt = '',
    this.enabled = false,
    this.cron,
    this.once,
    this.next,
    this.project = '',
    this.projectName = '',
    this.session,
    this.worktree = false,
    this.runs = const [],
  });

  factory LinkSchedule.fromJson(Map<String, Object?> json) => LinkSchedule(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    prompt: json['prompt'] as String? ?? '',
    enabled: json['enabled'] == true,
    cron: json['cron'] as String?,
    once: _time(json['once']),
    next: _time(json['next']),
    project: json['project'] as String? ?? '',
    projectName: json['projectName'] as String? ?? '',
    session: json['session'] as String?,
    worktree: json['worktree'] == true,
    runs: [
      for (final run in (json['runs'] as List?) ?? const [])
        if (run is Map) LinkScheduleRun.fromJson(run.cast<String, Object?>()),
    ],
  );

  final String id;
  final String name;

  /// What its agent is asked each time.
  final String prompt;
  final bool enabled;

  /// When it runs: the times of a cron expression of five fields, in the
  /// desktop's local time, or [once].
  final String? cron;
  final DateTime? once;

  /// When it runs next; none while it is off, or has no time to come.
  final DateTime? next;

  /// The project it works in, as the phone has it ([ProjectInfo.path]),
  /// and its name: the phone may not be told of the project.
  final String project;
  final String projectName;

  /// The agent it goes on in; null for a new one each time.
  final String? session;

  /// Whether each new one works in a worktree of its own.
  final bool worktree;

  /// Its last runs, the newest first.
  final List<LinkScheduleRun> runs;

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    if (prompt.isNotEmpty) 'prompt': prompt,
    if (enabled) 'enabled': true,
    'cron': ?cron,
    'once': ?once?.toUtc().toIso8601String(),
    'next': ?next?.toUtc().toIso8601String(),
    'project': project,
    'projectName': projectName,
    'session': ?session,
    if (worktree) 'worktree': true,
    if (runs.isNotEmpty) 'runs': [for (final run in runs) run.toJson()],
  };
}

/// One time a task was due, and what came of it.
class LinkScheduleRun {
  const LinkScheduleRun({
    required this.id,
    required this.at,
    required this.state,
    this.session,
    this.why,
  });

  factory LinkScheduleRun.fromJson(Map<String, Object?> json) =>
      LinkScheduleRun(
        id: json['id'] as String? ?? '',
        at: _time(json['at']) ?? DateTime.fromMillisecondsSinceEpoch(0),
        state: json['state'] as String? ?? '',
        session: json['session'] as String?,
        why: json['why'] as String?,
      );

  final String id;

  /// When it was to run.
  final DateTime at;

  /// `starting`, `running`, `waiting` (on the user), `done`, `failed`,
  /// `skipped` or `stopped`.
  final String state;

  /// Its agent, to open; none where it came to none, or that is gone.
  final String? session;

  /// Why it did not go through, in the desktop's language.
  final String? why;

  Map<String, Object?> toJson() => {
    'id': id,
    'at': at.toUtc().toIso8601String(),
    'state': state,
    'session': ?session,
    'why': ?why,
  };
}

DateTime? _time(Object? json) =>
    json is String ? DateTime.tryParse(json)?.toLocal() : null;
