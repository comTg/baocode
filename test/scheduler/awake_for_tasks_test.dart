import 'dart:io';

import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/platform/stay_awake.dart';
import 'package:baocode/platform/stay_awake_io.dart';
import 'package:baocode/scheduler/scheduled_task.dart';
import 'package:baocode/scheduler/task_scheduler_service.dart';
import 'package:baocode/scheduler/workspace_schedule_dispatcher.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../kernel_test.dart' show FakeCli;

void main() {
  testWidgets('awake while a task is at work; not while it waits on the user, '
      'nor for ever', (tester) async {
    final clis = <FakeCli>[];
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'claude-code',
      label: 'Claude Code',
      icon: Icons.auto_awesome_rounded,
      description: '',
      create: (context) {
        final cli = FakeCli();
        clis.add(cli);
        return ClaudeCodeKernel(descriptor, context, start: (_) async => cli);
      },
    );
    final workspace = Workspace(kernels: [descriptor]);
    final awake = _Awake();
    final dispatcher = WorkspaceScheduleDispatcher(
      workspace: workspace,
      onSessionIdle: () {},
      stayAwake: awake,
    );

    Future<FakeCli> run(String project) async {
      final result = await dispatcher.dispatch(
        ScheduledTask(
          id: project,
          name: project,
          prompt: 'x',
          cwd: '/tmp/$project',
          newChat: true,
          spec: ScheduleSpec.once(DateTime(2026, 6, 15, 10, 1)),
          createdAt: DateTime(2026, 6, 15, 10),
        ),
        'x',
      );
      expect(result.outcome, ScheduleDispatchOutcome.delivered);
      await tester.pump(const Duration(milliseconds: 10));
      return clis.last;
    }

    Future<void> end(FakeCli cli) async {
      cli.push({'type': 'result', 'subtype': 'success', 'is_error': false});
      await tester.pump(const Duration(milliseconds: 10));
    }

    // The user's own work does not keep it awake.
    workspace
        .startAgent(workspace.projectAt('/tmp/own'))
        .session
        .send(const ComposerMessage(text: 'mine'));
    await tester.pump(const Duration(milliseconds: 10));
    expect(awake.log, isEmpty);

    final a = await run('a');
    expect(awake.log, ['start']);
    final b = await run('b');
    await end(a);
    expect(awake.log, ['start']);
    b.push({
      'type': 'control_request',
      'request_id': 'p1',
      'request': {
        'subtype': 'can_use_tool',
        'tool_name': 'Bash',
        'input': {'command': 'ls'},
      },
    });
    await tester.pump(const Duration(milliseconds: 10));
    expect(awake.log, ['start', 'stop']);
    b.push({'type': 'control_cancel_request', 'request_id': 'p1'});
    await tester.pump(const Duration(milliseconds: 10));
    expect(awake.log, ['start', 'stop', 'start']);

    // One that hangs.
    await tester.pump(const Duration(hours: 6));
    expect(awake.log, ['start', 'stop', 'start', 'stop']);
    await end(b);

    // One whose conversation is deleted.
    await run('c');
    expect(awake.log.last, 'start');
    workspace.delete(
      workspace.threads.firstWhere((t) => t.project.path == '/tmp/c'),
    );
    await tester.pump(const Duration(milliseconds: 10));
    expect(awake.log.last, 'stop');

    await run('d');
    expect(awake.log.last, 'start');
    dispatcher.dispose();
    expect(awake.log.last, 'stop');
    workspace.dispose();
    await tester.pump(const Duration(minutes: 1));
  });

  test('a command is run for as long as it is on', () async {
    final folder = Directory.systemTemp.createTempSync('awake');
    addTearDown(() => folder.deleteSync(recursive: true));
    final alive = File('${folder.path}/alive');
    final awake = ProcessStayAwake([
      'sh',
      '-c',
      'echo \$\$ > "${alive.path}"; exec sleep 30',
    ]);
    Future<bool> running() async {
      if (!alive.existsSync()) return false;
      final pid = alive.readAsStringSync().trim();
      if (pid.isEmpty) return false;
      return (await Process.run('kill', ['-0', pid])).exitCode == 0;
    }

    Future<void> until(bool wanted) async {
      for (var i = 0; i < 250 && await running() != wanted; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(await running(), wanted);
    }

    awake
      ..start()
      ..start();
    await until(true);
    awake.stop();
    await until(false);
    // Off before it came up: not left running.
    alive.deleteSync();
    awake
      ..start()
      ..stop();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(await running(), isFalse);
  }, skip: Platform.isWindows ? 'No sh' : null);

  test('one that is not there is done without', () async {
    ProcessStayAwake(['no-such-command'])
      ..start()
      ..stop();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });

  test('one that is not there is done without', () async {
    ProcessStayAwake(['no-such-command'])
      ..start()
      ..stop();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });
}

class _Awake implements StayAwake {
  final List<String> log = [];

  @override
  void start() => log.add('start');

  @override
  void stop() => log.add('stop');
}
