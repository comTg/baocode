import 'package:bao_agent/cron.dart';
import 'package:flutter/foundation.dart';

/// When a scheduled task runs: once, or at the times of a cron expression.
@immutable
sealed class TaskTime {
  const TaskTime();

  /// Its first time after [after]; null for none.
  DateTime? next(DateTime after);

  /// The next one after [now], the run planned for [planned] taken up.
  DateTime? following(DateTime planned, DateTime now) => next(now);

  /// The last of its times from [planned] (one of them) to [now]: of the
  /// runs missed while the app was closed or the computer slept, the one
  /// to make up for. None of those before [since] is looked at.
  DateTime latest(DateTime planned, DateTime now, {required DateTime since}) =>
      planned;

  Map<String, Object?> toJson();

  /// Null for what is not one.
  static TaskTime? fromJson(Object? json) => switch (json) {
    {'once': final String at} => switch (DateTime.tryParse(at)) {
      final at? => OnceAt(at.toLocal()),
      null => null,
    },
    {'cron': final String source} => CronAt.tryParse(source),
    _ => null,
  };
}

class OnceAt extends TaskTime {
  const OnceAt(this.at);

  final DateTime at;

  @override
  DateTime? next(DateTime after) => at.isAfter(after) ? at : null;

  @override
  Map<String, Object?> toJson() => {'once': at.toUtc().toIso8601String()};

  @override
  bool operator ==(Object other) =>
      other is OnceAt && other.at.isAtSameMomentAs(at);

  @override
  int get hashCode => at.millisecondsSinceEpoch.hashCode;
}

/// At the times of a five-field cron expression, in local time.
class CronAt extends TaskTime {
  const CronAt._(this.source, this._expression);

  /// [source] read; null when it is none, or never comes.
  static CronAt? tryParse(String source) {
    final text = source.trim().split(RegExp(r'\s+')).join(' ');
    try {
      final expression = CronExpression.parse(text);
      if (expression.next(DateTime.now()) == null) return null;
      return CronAt._(text, expression);
    } on FormatException {
      return null;
    }
  }

  final String source;
  final CronExpression _expression;

  @override
  DateTime? next(DateTime after) => _expression.next(after);

  /// Not the same time of day again as the clocks go back: a daily task
  /// runs once that day too. One for every hour does run in both.
  @override
  DateTime? following(DateTime planned, DateTime now) {
    final at = next(now);
    if (at == null || _everyHour || !_sameMinute(at, planned)) return at;
    return next(at);
  }

  bool get _everyHour => source.split(' ')[1].startsWith('*');

  static bool _sameMinute(DateTime a, DateTime b) =>
      a.year == b.year &&
      a.month == b.month &&
      a.day == b.day &&
      a.hour == b.hour &&
      a.minute == b.minute;

  @override
  DateTime latest(DateTime planned, DateTime now, {required DateTime since}) {
    var last = planned;
    var at = planned.isBefore(since) ? next(since) : next(planned);
    while (at != null && !at.isAfter(now)) {
      last = at;
      at = next(at);
    }
    return last;
  }

  @override
  Map<String, Object?> toJson() => {'cron': source};

  @override
  bool operator ==(Object other) => other is CronAt && other.source == source;

  @override
  int get hashCode => source.hashCode;
}

/// How often a task runs, as its page offers it.
enum TaskRepeat { once, hourly, daily, weekdays, weekly, cron }

/// A [TaskTime] as its page shows it: how often, and the parts of its time
/// that go with it.
@immutable
class TaskTimeParts {
  const TaskTimeParts({
    required this.repeat,
    this.minutes = 9 * 60,
    this.weekday = DateTime.monday,
    this.date,
    this.cron = '',
  });

  /// [time]'s: an expression that is none of the usual ones as it is.
  factory TaskTimeParts.of(TaskTime time) {
    switch (time) {
      case OnceAt(:final at):
        return TaskTimeParts(
          repeat: TaskRepeat.once,
          minutes: at.hour * 60 + at.minute,
          date: DateTime(at.year, at.month, at.day),
          weekday: at.weekday,
        );
      case CronAt(:final source):
        final match = _usual.firstMatch(source);
        if (match == null) {
          return TaskTimeParts(repeat: TaskRepeat.cron, cron: source);
        }
        final minute = int.parse(match[1]!);
        final days = match[3]!;
        if (match[2] == '*') {
          return days == '*'
              ? TaskTimeParts(
                  repeat: TaskRepeat.hourly,
                  minutes: 9 * 60 + minute,
                  cron: source,
                )
              : TaskTimeParts(repeat: TaskRepeat.cron, cron: source);
        }
        final day = int.tryParse(days);
        return TaskTimeParts(
          repeat: switch (days) {
            '*' => TaskRepeat.daily,
            '1-5' => TaskRepeat.weekdays,
            _ => TaskRepeat.weekly,
          },
          minutes: int.parse(match[2]!) * 60 + minute,
          weekday: switch (day) {
            null => DateTime.monday,
            0 || 7 => DateTime.sunday,
            final day => day,
          },
          cron: source,
        );
    }
  }

  static final _usual = RegExp(
    r'^(\d{1,2}) (\d{1,2}|\*) \* \* (\*|1-5|[0-7])$',
  );

  final TaskRepeat repeat;

  /// The time of day, in minutes from midnight; only its minute, hourly.
  final int minutes;

  /// As [DateTime.weekday] has it, weekly.
  final int weekday;

  /// The day, once.
  final DateTime? date;
  final String cron;

  int get hour => minutes ~/ 60;
  int get minute => minutes % 60;

  /// The time they make; null for none yet (no day, an expression that is
  /// not one).
  TaskTime? get time => switch (repeat) {
    TaskRepeat.once => switch (date) {
      final date? => OnceAt(
        DateTime(date.year, date.month, date.day, hour, minute),
      ),
      null => null,
    },
    TaskRepeat.hourly => CronAt.tryParse('$minute * * * *'),
    TaskRepeat.daily => CronAt.tryParse('$minute $hour * * *'),
    TaskRepeat.weekdays => CronAt.tryParse('$minute $hour * * 1-5'),
    TaskRepeat.weekly => CronAt.tryParse('$minute $hour * * ${weekday % 7}'),
    TaskRepeat.cron => CronAt.tryParse(cron),
  };

  TaskTimeParts copyWith({
    TaskRepeat? repeat,
    int? minutes,
    int? weekday,
    DateTime? date,
    String? cron,
  }) => TaskTimeParts(
    repeat: repeat ?? this.repeat,
    minutes: minutes ?? this.minutes,
    weekday: weekday ?? this.weekday,
    date: date ?? this.date,
    cron: cron ?? this.cron,
  );
}
