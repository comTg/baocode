import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/src/engine/scheduler.dart';

/// The scheduler on the night the clocks go back, for features_test.dart to
/// run in a process of its own: a process's time zone is set as it starts.
void main() {
  // 01:30 for the second time, in the US on 1 November 2026.
  final now = DateTime.utc(2026, 11, 1, 6, 30, 12).toLocal();
  var fired = 0;
  final scheduler = Scheduler(cwd: '.', onFire: (_) => fired++);
  final job = CronJob(
    id: 'clocks',
    cron: '*/5 * * * *',
    prompt: 'check',
    recurring: true,
    durable: false,
    createdAt: now,
  )..due = now;
  scheduler.jobs[job.id] = job;
  for (var second = 0; second < 10; second++) {
    scheduler.tick(now.add(Duration(seconds: second)));
  }
  stdout.writeln(
    jsonEncode({
      'offsetHours': now.timeZoneOffset.inHours,
      'next': CronExpression.parse('* * * * *')
          .next(now)!
          .toUtc()
          .toIso8601String(),
      'fired': fired,
    }),
  );
}
