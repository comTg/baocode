import 'package:baocode/schedule/task_time.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the usual times are shown as such, others as their expression', () {
    void same(String cron, TaskRepeat repeat, {int? minutes, int? weekday}) {
      final parts = TaskTimeParts.of(CronAt.tryParse(cron)!);
      expect(parts.repeat, repeat, reason: cron);
      if (minutes != null) expect(parts.minutes, minutes, reason: cron);
      if (weekday != null) expect(parts.weekday, weekday, reason: cron);
      final again = parts.time! as CronAt;
      final from = DateTime(2026, 6, 3, 12);
      expect(again.next(from), CronAt.tryParse(cron)!.next(from), reason: cron);
    }

    same('5 9 * * *', TaskRepeat.daily, minutes: 9 * 60 + 5);
    same('30 18 * * 1-5', TaskRepeat.weekdays, minutes: 18 * 60 + 30);
    same('0 8 * * 0', TaskRepeat.weekly, weekday: DateTime.sunday);
    same('0 8 * * 7', TaskRepeat.weekly, weekday: DateTime.sunday);
    same('0 8 * * 3', TaskRepeat.weekly, weekday: DateTime.wednesday);
    same('15 * * * *', TaskRepeat.hourly);
    same('*/10 * * * *', TaskRepeat.cron);
    same('15 * * * 1-5', TaskRepeat.cron);
    same('0 9 1 * *', TaskRepeat.cron);
  });

  test('what is no expression, or never comes, is no time', () {
    for (final bad in ['', 'daily', '61 * * * *', '0 0 30 2 *', '* * * *']) {
      expect(CronAt.tryParse(bad), isNull, reason: bad);
    }
    expect(const TaskTimeParts(repeat: TaskRepeat.once).time, isNull);
    expect(TaskTime.fromJson({'cron': 'nope'}), isNull);
    expect(TaskTime.fromJson(null), isNull);
  });

  test('kept and read as it was', () {
    for (final time in <TaskTime>[
      OnceAt(DateTime(2026, 12, 24, 14, 30)),
      CronAt.tryParse('*/5  * * * *')!,
    ]) {
      expect(TaskTime.fromJson(time.toJson()), time);
    }
  });

  test('of the times missed, the last', () {
    final daily = CronAt.tryParse('0 9 * * *')!;
    final now = DateTime(2026, 6, 10, 12);
    final since = now.subtract(const Duration(days: 7));
    expect(
      daily.latest(DateTime(2026, 6, 5, 9), now, since: since),
      DateTime(2026, 6, 10, 9),
    );
    // Long ago: not gone through one by one, the last all the same.
    expect(
      daily.latest(DateTime(2020, 1, 1, 9), now, since: since),
      DateTime(2026, 6, 10, 9),
    );
    // None since: as it was.
    final monthly = CronAt.tryParse('0 9 1 * *')!;
    expect(
      monthly.latest(DateTime(2026, 6, 1, 9), now, since: since),
      DateTime(2026, 6, 1, 9),
    );
  });

  // Where the clocks change (run with TZ=America/New_York to have it so).
  test('a time of day comes once as the clocks go back; every hour is '
      'every hour', () {
    DateTime? back;
    for (
      var at = DateTime.utc(2026);
      at.year == 2026;
      at = at.add(const Duration(hours: 1))
    ) {
      final after = at.add(const Duration(hours: 1)).toLocal();
      if (after.timeZoneOffset < at.toLocal().timeZoneOffset) {
        back = after;
        break;
      }
    }
    if (back == null) return markTestSkipped('No change of the clocks here');
    // [back]'s hour is there twice: [first], and an hour on.
    final first = back.subtract(const Duration(hours: 1));
    expect(first.hour, back.hour);
    final half = first.add(const Duration(minutes: 30));

    final daily = CronAt.tryParse('30 ${back.hour} * * *')!;
    expect(daily.next(first)!.isAtSameMomentAs(half), isTrue);
    final following = daily.following(
      half,
      half.add(const Duration(seconds: 2)),
    )!;
    expect(following.day, isNot(back.day));
    expect((following.hour, following.minute), (back.hour, 30));

    final hourly = CronAt.tryParse('30 * * * *')!;
    expect(
      hourly
          .following(half, half.add(const Duration(seconds: 2)))!
          .difference(half),
      const Duration(hours: 1),
    );

    // Through the hour that comes twice, always on.
    final often = CronAt.tryParse('*/5 * * * *')!;
    var at = first;
    for (var i = 0; i < 36; i++) {
      final next = often.next(at)!;
      expect(next.difference(at), const Duration(minutes: 5));
      at = next;
    }
  });
}
