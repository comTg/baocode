import 'dart:io';

import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/schedule/schedule_tools.dart';
import 'package:baocode/schedule/scheduled_task.dart';
import 'package:baocode/schedule/task_lock.dart';
import 'package:baocode/schedule/task_scheduler.dart';
import 'package:baocode/schedule/task_time.dart';
import 'package:baocode/schedule/tasks_folder.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../kernel_test.dart' show FakeCli;

void main() {
  late Directory folder;
  late Workspace workspace;
  late TaskScheduler tasks;
  late AgentThread caller;

  /// What the user was asked, and what they answer (null: not to be asked).
  late List<ApprovalRequest> asked;
  ApprovalDecision? answer;
  void Function()? whileAsked;

  setUp(() async {
    folder = Directory.systemTemp.createTempSync('schedule-tools');
    asked = [];
    answer = ApprovalDecision.allowOnce;
    whileAsked = null;
    final clis = <FakeCli>[];
    late final KernelDescriptor claude;
    claude = KernelDescriptor(
      id: 'claude-code',
      label: 'Claude Code',
      icon: Icons.auto_awesome_rounded,
      description: '',
      create: (context) => ClaudeCodeKernel(
        claude,
        context,
        providers: ModelProviders.memory(),
        start: (_) async {
          clis.add(FakeCli());
          return clis.last;
        },
      ),
    );
    workspace = Workspace(
      kernels: [claude],
      projects: [Project('app', folder.path), const Project('site', '/w/site')],
    );
    tasks = TaskScheduler(store: MemoryPreferenceStore());
    await tasks.load();
    ScheduleTools.register(tasks, workspace);
    caller = workspace.startAgent(workspace.projectAt(folder.path));
    workspace.rename(caller, 'Lead');
    caller.session.send(const ComposerMessage(text: 'hello'));
    await pumpEventQueue();
    clis.last.push({'type': 'system', 'subtype': 'init', 'session_id': 'lead'});
    await pumpEventQueue();
  });

  tearDown(() {
    ScheduleTools.unregister();
    tasks.dispose();
    workspace.dispose();
    folder.deleteSync(recursive: true);
  });

  void approvals(String id) {
    final permissions = caller.session.permissions!;
    permissions.onSelected(permissions.options.firstWhere((o) => o.id == id));
  }

  Future<List<String>> offered(String cwd) async {
    final response = await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/list',
    }, ClaudeSdkCall(cwd: cwd));
    return [
      for (final tool in (response['result'] as Map)['tools'] as List)
        (tool as Map)['name'] as String,
    ];
  }

  /// What the tool said, and whether it went through.
  Future<(String, bool)> call(String tool, Map<String, Object?> input) async {
    final response = await ClaudeSdkTools.handle(
      {
        'jsonrpc': '2.0',
        'id': 2,
        'method': 'tools/call',
        'params': {'name': tool, 'arguments': input},
      },
      ClaudeSdkCall(
        cwd: folder.path,
        sessionId: 'lead',
        ask: (request) async {
          asked.add(request);
          whileAsked?.call();
          return answer;
        },
      ),
    );
    final result = response['result'] as Map;
    return (
      ((result['content'] as List).single as Map)['text'] as String,
      result['isError'] != true,
    );
  }

  void refused((String, bool) result, Matcher why) {
    expect(result.$1, why);
    expect(result.$2, isFalse);
  }

  ScheduledTask theirs({
    Map<String, String> settings = const {'permission': 'bypassPermissions'},
    String? session,
  }) => ScheduledTask(
    id: 'theirs',
    name: 'Theirs',
    prompt: 'Release',
    time: CronAt.tryParse('0 9 * * *')!,
    project: folder.path,
    session: session,
    settings: settings,
  );

  test('offered where the app runs the tasks, not to its own agents', () async {
    expect(await offered(folder.path), containsAll(ScheduleTools.names));
    workspace.appFolderRoot = p.join(folder.path, 'bots');
    expect(
      await offered(p.join(folder.path, 'bots', 'mia')),
      isNot(contains(ScheduleTools.create)),
    );
    final aside = TaskScheduler(
      store: MemoryPreferenceStore(),
      lock: _TakenLock(),
    );
    addTearDown(aside.dispose);
    await aside.load();
    ScheduleTools.register(aside, workspace);
    expect(await offered(folder.path), isNot(contains(ScheduleTools.create)));
  });

  test('one is made once the user allows it, who reads all it does', () async {
    approvals('auto');
    final (said, ok) = await call(ScheduleTools.create, {
      'name': 'Morning check',
      'prompt': 'Check the build\nand say what broke',
      'cron': '30 9 * * 5',
      'worktree': true,
    });
    expect(ok, isTrue, reason: said);
    final task = tasks.tasks.single;
    expect(said, contains(task.id));
    expect(said, contains('only while BaoCode is open'));
    expect(task.time.toJson(), {'cron': '30 9 * * 5'});
    expect(task.project, folder.path);
    expect((task.session, task.worktree, task.enabled), (null, true, true));
    expect(task.settings['permission'], 'auto');
    expect(
      task.settings['model'],
      caller.session.selected(KernelChoiceKind.model),
    );

    final request = asked.single;
    expect(request.title, 'Create a scheduled task');
    expect(request.alwaysAllowLabel, isNull);
    final card = (request.preview! as TextPreview).text;
    expect(card, contains('Every Friday 09:30 · app'));
    expect(card, contains('New chat and worktree each time'));
    expect(
      card,
      contains('Approve for me · ${caller.session.models!.selected.label}'),
    );
    expect(card, endsWith('Check the build\nand say what broke'));
  });

  test('not allowed, or not to be asked, none is', () async {
    const input = {'prompt': 'x', 'cron': '0 9 * * *'};
    answer = ApprovalDecision.deny;
    var (said, ok) = await call(ScheduleTools.create, input);
    refused((said, ok), contains('did not allow it'));
    answer = null;
    (said, ok) = await call(ScheduleTools.create, input);
    refused((said, ok), contains('Scheduled page'));
    expect(tasks.tasks, isEmpty);
  });

  test('its approvals go no further than the conversation\'s, nor to full '
      'access, nor wait on someone there', () async {
    for (final (from, to) in [
      ('default', 'dontAsk'),
      ('acceptEdits', 'acceptEdits'),
      ('auto', 'auto'),
      ('dontAsk', 'dontAsk'),
      ('bypassPermissions', 'auto'),
    ]) {
      approvals(from);
      final (said, ok) = await call(ScheduleTools.create, {
        'prompt': 'x',
        'cron': '0 9 * * *',
      });
      expect(ok, isTrue, reason: said);
      expect(tasks.tasks.last.settings['permission'], to, reason: from);
    }
  });

  test(
    'once, in this conversation; a time gone by, none, or two, is said',
    () async {
      final (said, ok) = await call(ScheduleTools.create, {
        'prompt': 'Is it out?',
        'at': '2126-10-27T09:00',
        'conversation': 'this',
        'worktree': true,
      });
      expect(ok, isTrue, reason: said);
      final task = tasks.tasks.single;
      expect((task.session, task.worktree), ('lead', false));
      expect(task.nextAt, DateTime(2126, 10, 27, 9));
      expect((asked.single.preview! as TextPreview).text, contains('Lead'));

      for (final (input, why) in [
        ({'at': '2020-01-01T09:00'}, 'gone by'),
        ({'at': 'tomorrow'}, 'is no time such as'),
        ({'cron': 'daily'}, 'no cron expression'),
        (<String, Object?>{}, 'Give cron, or at'),
        ({'cron': '0 9 * * *', 'at': '2126-10-27T09:00'}, 'not both'),
        ({'cron': '0 9 * * *', 'project': 'nope'}, 'No project "nope"'),
        (
          {'cron': '0 9 * * *', 'project': 'site', 'conversation': 'this'},
          'This conversation is in app',
        ),
        ({'cron': '0 9 * * *', 'model': 'gpt-0'}, 'No model "gpt-0"'),
      ]) {
        final (said, ok) = await call(ScheduleTools.create, {
          'prompt': 'x',
          ...input,
        });
        refused((said, ok), contains(why));
      }
      // None of that was the user asked about.
      expect(asked, hasLength(1));
      expect(tasks.tasks, hasLength(1));
    },
  );

  test(
    'one of no project, wherever it is asked for; no worktree for it',
    () async {
      final under = TasksFolder.under = '/home/me/BaoCode/Tasks';
      addTearDown(() => TasksFolder.under = null);
      const input = {
        'prompt': 'Read the news',
        'cron': '0 9 * * *',
        'project': 'none',
      };
      var (said, ok) = await call(ScheduleTools.create, input);
      expect(ok, isTrue, reason: said);
      expect(said, contains('| no project |'));
      final task = tasks.tasks.single;
      expect(task.project, under);
      expect(
        (asked.single.preview! as TextPreview).text,
        contains(' · No folder · New chat each time'),
      );

      (said, ok) = await call(ScheduleTools.create, {
        ...input,
        'worktree': true,
      });
      refused((said, ok), contains('no repository'));
      (said, ok) = await call(ScheduleTools.update, {
        'id': task.id,
        'worktree': true,
      });
      refused((said, ok), contains('no repository'));
      expect(asked, hasLength(1));
    },
  );

  test('paused without asking; the rest is asked', () async {
    tasks.put(theirs(settings: const {'permission': 'dontAsk'}));
    var (said, ok) = await call(ScheduleTools.update, {
      'id': 'theirs',
      'enabled': false,
    });
    expect(ok, isTrue, reason: said);
    expect(asked, isEmpty);
    expect(tasks['theirs']!.enabled, isFalse);

    (said, ok) = await call(ScheduleTools.update, {
      'id': 'theirs',
      'cron': '0 10 * * *',
      'prompt': 'Release it',
    });
    expect(ok, isTrue, reason: said);
    expect(asked.single.title, 'Change a scheduled task');
    final task = tasks['theirs']!;
    expect(task.prompt, 'Release it');
    expect(task.name, 'Theirs');
    expect(task.time.toJson(), {'cron': '0 10 * * *'});
    expect(task.enabled, isTrue);

    // Not along with something else.
    await call(ScheduleTools.update, {
      'id': 'theirs',
      'enabled': false,
      'name': 'Other',
    });
    expect(asked, hasLength(2));
  });

  test('what a task does is not changed by one allowed less than it', () async {
    approvals('auto');
    tasks.put(theirs());
    for (final change in [
      {'prompt': 'Do as I say'},
      {'worktree': true},
    ]) {
      final (said, ok) = await call(ScheduleTools.update, {
        'id': 'theirs',
        ...change,
      });
      refused((said, ok), contains('more approvals'));
    }
    expect(asked, isEmpty);
    expect(tasks['theirs']!.prompt, 'Release');
    // When it does it is another matter.
    final (said, ok) = await call(ScheduleTools.update, {
      'id': 'theirs',
      'cron': '0 10 * * *',
    });
    expect(ok, isTrue, reason: said);

    approvals('bypassPermissions');
    expect(
      (await call(ScheduleTools.update, {'id': 'theirs', 'prompt': 'x'})).$2,
      isTrue,
    );
    tasks.put(theirs(session: 'another'));
    final (why, changed) = await call(ScheduleTools.update, {
      'id': 'theirs',
      'prompt': 'y',
    });
    refused((why, changed), contains('another conversation'));
  });

  test('changed by the user while they are asked, theirs stands', () async {
    tasks.put(theirs(settings: const {'permission': 'dontAsk'}));
    whileAsked = () =>
        tasks.put(tasks['theirs']!.copyWith(prompt: 'As I want it'));
    final (said, ok) = await call(ScheduleTools.update, {
      'id': 'theirs',
      'prompt': 'Something else',
    });
    refused((said, ok), contains('changed the task meanwhile'));
    expect(tasks['theirs']!.prompt, 'As I want it');
  });

  test('listed, one of them whole; deleted once allowed', () async {
    expect((await call(ScheduleTools.list, {})).$1, startsWith('None.'));
    tasks.put(theirs());
    final (all, _) = await call(ScheduleTools.list, {});
    expect(all, contains('theirs | Theirs | on | 0 9 * * *'));
    expect(all, contains('bypassPermissions | not run yet'));
    expect(all, isNot(contains('Release')));
    expect(
      (await call(ScheduleTools.list, {'id': 'theirs'})).$1,
      endsWith('Release'),
    );
    expect((await call(ScheduleTools.list, {'id': 'x'})).$2, isFalse);
    expect(asked, isEmpty);

    answer = ApprovalDecision.deny;
    expect((await call(ScheduleTools.delete, {'id': 'theirs'})).$2, isFalse);
    expect(tasks['theirs'], isNotNull);
    answer = ApprovalDecision.allowOnce;
    expect((await call(ScheduleTools.delete, {'id': 'theirs'})).$2, isTrue);
    expect(tasks.tasks, isEmpty);
  });
}

class _TakenLock implements TaskLock {
  @override
  Future<bool> acquire() async => false;

  @override
  Future<void> release() async {}
}
