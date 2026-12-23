import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../kernel/agent_kernel.dart';
import '../workspace/workspace.dart';
import 'scheduled_task.dart';
import 'task_scheduler.dart';
import 'task_setup.dart';
import 'task_time.dart';

/// Whether [scheduler] runs the jobs meant to outlast a session of BaoCode's
/// own core working in [cwd], those its project kept
/// (`.claude/scheduled_tasks.json`) taken on as scheduled tasks first.
///
/// Each session of the core ran them for itself, and so as many times as
/// there were sessions; none but the app does from then on.
Future<bool> takeOverCoreJobs(
  TaskScheduler scheduler,
  Workspace workspace,
  String cwd,
) async {
  await scheduler.load();
  if (!scheduler.leading || workspace.isAppFolder(cwd)) return false;
  final file = File(p.join(cwd, '.claude', 'scheduled_tasks.json'));
  final List<Object?> jobs;
  try {
    if (!file.existsSync()) return true;
    final kept = jsonDecode(await file.readAsString());
    if (kept is! Map || kept['tasks'] is! List) return true;
    jobs = kept['tasks'] as List<Object?>;
  } on Object {
    return true;
  }
  if (jobs.isEmpty) return true;
  final now = DateTime.now();
  final tasks = [
    for (final job in jobs) ?_taskOf(job, scheduler, workspace, cwd, now),
  ];
  // Kept here before they are not there: not lost to a crash in between,
  // nor run by the core if they could not be.
  if (tasks.isNotEmpty && !await scheduler.adopt(tasks)) return false;
  try {
    await file.writeAsString('{"tasks": []}\n');
  } on FileSystemException catch (error) {
    debugPrint('Scheduled jobs left in ${file.path}: $error');
    for (final task in tasks) {
      scheduler.remove(task.id);
    }
    return false;
  }
  return true;
}

/// How long the core let a job go on, as it told the user then: one that
/// old had ended.
const _lasted = Duration(days: 7);

ScheduledTask? _taskOf(
  Object? job,
  TaskScheduler scheduler,
  Workspace workspace,
  String cwd,
  DateTime now,
) {
  if (job is! Map) return null;
  final cron = CronAt.tryParse('${job['cron']}');
  final prompt = '${job['prompt'] ?? ''}'.trim();
  if (cron == null || prompt.isEmpty) return null;
  final created = switch (job['createdAt']) {
    final int ms => DateTime.fromMillisecondsSinceEpoch(ms),
    _ => now,
  };
  if (now.difference(created) >= _lasted) return null;
  final recurring = job['recurring'] != false;
  final next = recurring ? cron.next(now) : cron.next(created);
  if (next == null) return null;
  final project = workspace.projectAt(cwd);
  final kernel = workspace.kernels
      .where((kernel) => kernel.id == 'claude-code')
      .firstOrNull;
  if (kernel == null) return null;
  final line = prompt.split('\n').first.trim();
  return ScheduledTask(
    id: scheduler.newId(),
    name: line.length > 60 ? '${line.substring(0, 60)}…' : line,
    prompt: prompt,
    time: recurring ? cron : OnceAt(next),
    project: cwd,
    kernel: kernel.id,
    settings: _settings(workspace, project, kernel),
    nextAt: next,
  );
}

/// What a task made for the user starts on: as their new conversations do,
/// but on approvals that wait on no one.
Map<String, String> _settings(
  Workspace workspace,
  Project project,
  KernelDescriptor kernel,
) {
  final settings = {...workspace.newAgentSetup(project).settings}
    ..remove(KernelChoiceKind.mode.name);
  final codex = ValueNotifier(false);
  final session = TaskSetup.conversation(
    workspace,
    project,
    kernel: kernel,
    settings: settings,
    codexAgentEnabled: codex,
  );
  try {
    TaskSetup.settleApprovals(session);
    return TaskSetup.of(session, settings);
  } finally {
    session.dispose();
    codex.dispose();
  }
}
