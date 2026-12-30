import 'dart:async';
import 'dart:io';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart';
import 'package:baocode/chat/session_links.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:baocode/kernel/claude_code/mock_claude_code_transport.dart';
import 'package:baocode/kernel/qoder/qoder_edition.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/workspace/session_links_host.dart';
import 'package:baocode/workspace/session_tools.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final launches = <ClaudeLaunch>[];
  late ModelProviders providers;
  late KernelDescriptor kernel;
  kernel = KernelDescriptor(
    id: 'claude-code',
    label: 'Claude Code',
    icon: Icons.auto_awesome_rounded,
    description: '',
    create: (context) => ClaudeCodeKernel(
      kernel,
      context,
      providers: providers,
      start: (launch) async {
        launches.add(launch);
        return _OwnSession(
          await MockClaudeCodeTransport.start(launch),
          launch.resume ?? 'session-${launches.length}',
        );
      },
    ),
  );
  late Workspace workspace;
  late String app;
  var on = true;

  setUp(() {
    launches.clear();
    providers = ModelProviders.memory();
    addTearDown(providers.dispose);
    on = true;
    SessionToolsSetting.current = () => on;
    // As Git spells it (macOS's temp folder is a link).
    app = Directory.systemTemp
        .createTempSync('session-tools')
        .resolveSymbolicLinksSync();
    workspace = Workspace(kernels: [kernel], projects: [Project('app', app)]);
    SessionTools.register(workspace);
  });

  tearDown(() {
    SessionTools.unregister();
    SessionToolsSetting.current = () => false;
    workspace.dispose();
    Directory(app).deleteSync(recursive: true);
  });

  Future<List<String>> offered(String cwd) async {
    final answer = await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/list',
    }, ClaudeSdkCall(cwd: cwd));
    return [
      for (final tool
          in ((answer['result'] as Map)['tools'] as List).cast<Map>())
        tool['name'] as String,
    ];
  }

  Future<String> call(
    String tool,
    Map<String, Object?> arguments, {
    String? from,
  }) async {
    final answer = await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 2,
      'method': 'tools/call',
      'params': {'name': tool, 'arguments': arguments},
    }, ClaudeSdkCall(cwd: app, sessionId: from));
    final result = answer['result'] as Map;
    return ((result['content'] as List).single as Map)['text'] as String;
  }

  /// [thread] started (its session known) and its turn stopped: the
  /// mock's own runs long.
  Future<void> settle(AgentThread thread) async {
    for (var i = 0; i < 500 && thread.session.sessionId == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    thread.session.stop();
    for (var i = 0; i < 500 && thread.session.isStreaming; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  test(
    'only with the setting on, and not to the app\'s own agents (#934)',
    () async {
      expect(await offered(app), containsAll(SessionTools.names));
      workspace.appFolderRoot = p.join(app, 'bots');
      expect(
        await offered(p.join(app, 'bots', 'mia')),
        isNot(contains('session_list')),
      );
      on = false;
      expect(await offered(app), isNot(contains('session_list')));
      // On unless turned off.
      expect(SessionToolsSetting.enabled(null), isTrue);
      expect(SessionToolsSetting.enabled(SessionToolsSetting.off), isFalse);
    },
  );

  test('an agent lists and reads the others, not itself; hands one work '
      'once, said so', () async {
    final lead = workspace.startAgent(workspace.projectAt(app));
    lead.session.send(const ComposerMessage(text: 'coordinate'));
    await settle(lead);
    final tests = workspace.startAgent(workspace.projectAt(app));
    workspace.rename(tests, 'Tests');
    tests.session.send(const ComposerMessage(text: 'run the tests'));
    await settle(tests);
    final leadId = lead.id!;
    final testsId = SessionTools.idOf(tests);

    final listed = await call('session_list', {}, from: leadId);
    expect(listed, contains('$testsId | app | Tests | idle'));
    expect(listed, isNot(contains(SessionTools.idOf(lead))));

    final started = launches.length;
    final read = await call('session_read', {'session': testsId}, from: leadId);
    expect(read, startsWith('"Tests" in app'));
    expect(read, contains('User: run the tests'));
    // Read, not woken.
    expect(launches, hasLength(started));

    expect(
      await call('session_send', {
        'session': testsId,
        'text': 'and lint',
      }, from: leadId),
      startsWith('Sent: it is on it'),
    );
    await settle(tests);
    final sent = [
      for (var i = 0; i < tests.session.itemCount; i++)
        if (tests.session.itemAt(i) case UserMessageItem(:final text)) text,
    ];
    expect(sent, contains('and lint'));
    expect(
      await call('session_send', {
        'session': testsId,
        'text': 'and lint',
      }, from: leadId),
      startsWith('Not delivered: the same message'),
    );
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(lead),
        'text': 'x',
      }, from: leadId),
      endsWith('That is this conversation.'),
    );

    expect(
      await call('session_wait', {
        'session': testsId,
        'seconds': 10,
      }, from: leadId),
      // Its turn cut short (see settle).
      startsWith('$testsId ("Tests") was stopped before it was done.'),
    );

    // At work: queued behind its turn, not cutting it short.
    tests.session.send(const ComposerMessage(text: 'and the docs'));
    for (var i = 0; i < 500 && !tests.session.isStreaming; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(
      await call('session_send', {
        'session': testsId,
        'text': 'then the changelog',
      }, from: leadId),
      startsWith('Queued'),
    );
    expect(tests.session.isStreaming, isTrue);
    expect(
      [for (final (_, message) in tests.session.queued) message.text],
      ['then the changelog'],
    );
    tests.session.stop();
  });

  /// [test] true, in time.
  Future<void> until(bool Function() test, {int seconds = 15}) async {
    for (var i = 0; i < seconds * 50 && !test(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(test(), isTrue);
  }

  /// The messages another agent sent [thread], by who sent them.
  List<(String, String)> fromAgents(AgentThread thread) => [
    for (var i = 0; i < thread.session.itemCount; i++)
      if (thread.session.itemAt(i) case UserMessageItem(
        :final text,
        fromAgent: final from?,
      ))
        (from, text),
  ];

  /// A lead agent, started and stopped: its approvals [permission].
  Future<AgentThread> lead({String permission = 'dontAsk'}) async {
    final lead = workspace.startAgent(workspace.projectAt(app));
    workspace.rename(lead, 'Lead');
    final permissions = lead.session.permissions!;
    permissions.onSelected(
      permissions.options.firstWhere((option) => option.id == permission),
    );
    lead.session.send(const ComposerMessage(text: 'coordinate'));
    await settle(lead);
    return lead;
  }

  AgentThread started(String answer) {
    final id = RegExp(r'Started: (\S+) in').firstMatch(answer)![1];
    return SessionTools.threadOf(workspace, id!)!;
  }

  test('a conversation started reports back by itself, its reply whole, '
      'as its card: once', () async {
    final boss = await lead();
    final answer = await call('session_new', {
      'text': 'look at the tests (quick)',
      'title': 'Tests',
    }, from: boss.id);
    expect(answer, startsWith('Started: '));
    final tests = started(answer);
    expect(tests.title, 'Tests');
    // As the lead's, its approvals; as its card, the message.
    expect(tests.session.selected(KernelChoiceKind.permission), 'dontAsk');
    await until(() => fromAgents(tests).isNotEmpty);
    expect(fromAgents(tests).single, ('Lead', 'look at the tests (quick)'));
    expect(
      await call('session_list', {'mine': true}, from: boss.id),
      allOf(contains('| Tests |'), endsWith('| yours')),
    );

    // Done: told the lead, with all it said.
    await until(() => fromAgents(boss).isNotEmpty);
    final (from, report) = fromAgents(boss).single;
    expect(from, 'Tests');
    // As the user reads it: what it said, whole.
    expect(report, _quickReply);
    // Each card names the conversation it came from; the lead's steps and
    // cards, the one it handed work to.
    UserMessageItem card(AgentThread thread) => [
      for (var i = 0; i < thread.session.itemCount; i++)
        if (thread.session.itemAt(i) case final UserMessageItem item
            when item.fromAgent != null)
          item,
    ].first;
    expect(card(tests).fromSession, boss.id);
    expect(card(boss).fromSession, tests.id);
    expect(SessionTools.handedFrom(boss.session, workspace), [tests]);
    expect(SessionTools.handedFrom(tests.session, workspace), isEmpty);
    await settle(boss);

    // Waited on: said by the wait, not told again.
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(tests),
        'text': 'and the docs (quick)',
      }, from: boss.id),
      startsWith('Sent'),
    );
    final waited = await call('session_wait', {
      'sessions': [SessionTools.idOf(tests)],
      'seconds': 10,
    }, from: boss.id);
    expect(
      waited,
      '${SessionTools.idOf(tests)} ("Tests") is done.\nIts reply:\n\n'
      '$_quickReply',
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fromAgents(boss), hasLength(1));

    expect(
      await call('session_changes', {
        'session': SessionTools.idOf(tests),
      }, from: boss.id),
      'It edited no files.',
    );
  });

  test('one waiting on the user says what for; not written to then; '
      'stopped by the lead, not reported', () async {
    final boss = await lead(permission: 'default');
    final tests = started(
      await call('session_new', {
        'text': 'fix the input (ask)',
        'title': 'Input',
      }, from: boss.id),
    );
    // It asks the user: told the lead.
    await until(() => fromAgents(boss).isNotEmpty);
    final (_, report) = fromAgents(boss).single;
    expect(report, 'Which one?\n- This\n- That');
    await settle(boss);
    // Answering it is the user's.
    expect(tests.session.pendingInteraction, isNotNull);
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(tests),
        'text': 'pick the first',
      }, from: boss.id),
      startsWith('Not delivered: it waits on the user. It asks them'),
    );
    final read = await call('session_read', {
      'session': SessionTools.idOf(tests),
      'full': true,
    }, from: boss.id);
    expect(read, contains('Only the user can answer it.'));
    expect(read, contains('From "Lead": fix the input (ask)'));
    expect(
      await call('session_read', {
        'session': SessionTools.idOf(tests),
        'skip': 1,
      }, from: boss.id),
      endsWith('From "Lead": fix the input (ask)'),
    );

    expect(
      await call('session_stop', {
        'session': SessionTools.idOf(tests),
      }, from: boss.id),
      'Stopped.',
    );
    await until(() => !tests.session.isStreaming);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fromAgents(boss), hasLength(1));
  });

  test('a Claude lead can list and start Qoder, not switch a running '
      'conversation across CLIs', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const flash = '@qoder/dfmodel';
    await providers.save(
      const ModelProvider(
        id: 'qoder',
        name: 'Qoder',
        protocol: ProviderProtocol.qoder,
        models: [
          ProviderModel(id: 'dfmodel', label: 'DeepSeek-Flash'),
          ProviderModel(id: 'auto', enabled: false),
        ],
      ),
    );
    final boss = await lead(permission: 'bypassPermissions');
    expect(
      boss.session.models!.options.map((o) => o.id),
      isNot(contains(flash)),
    );
    final count = workspace.threads.length;
    final listed = await call('session_models', {}, from: boss.id);
    expect(listed, contains('$flash | DeepSeek-Flash'));
    expect(listed, isNot(contains('@qoder/auto')));
    expect(workspace.threads, hasLength(count));
    expect(launches, hasLength(1));

    // Qoder is local only, even when a local lead names a remote project.
    const remote = 'ssh://host/project';
    await workspace.openFolder(remote);
    final before = workspace.threads.length;
    expect(
      await call('session_models', {'project': remote}, from: boss.id),
      allOf(contains('sonnet'), isNot(contains(flash))),
    );
    expect(
      await call('session_new', {
        'project': remote,
        'text': 'not delivered',
        'model': flash,
      }, from: boss.id),
      contains('No model "$flash"'),
    );
    expect(workspace.threads, hasLength(before));

    final answer = await call('session_new', {
      'text': 'check the code (quick)',
      'model': flash,
    }, from: boss.id);
    expect(answer, startsWith('Started: '));
    final worker = started(answer);
    expect(worker.session.selected(KernelChoiceKind.model), flash);
    await until(() => fromAgents(boss).isNotEmpty);
    expect(fromAgents(boss).single.$2, _quickReply);
    final launch = launches.firstWhere((l) => l.qoder == QoderEdition.global);
    expect(launch.model, 'dfmodel');
    expect(launch.permissionMode, 'default');
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(worker),
        'text': 'switch back',
        'model': 'sonnet',
      }, from: boss.id),
      contains('No model "sonnet"'),
    );
    expect(worker.session.selected(KernelChoiceKind.model), flash);
    await settle(boss);
  });

  test('what an agent starts a conversation on is not what the user\'s next '
      'one starts with', () async {
    final boss = await lead(permission: 'bypassPermissions');
    // The user's own pick since.
    final mine = workspace.startAgent(workspace.projectAt(app));
    workspace.rename(mine, 'Mine');
    final permissions = mine.session.permissions!;
    permissions.onSelected(
      permissions.options.firstWhere((option) => option.id == 'default'),
    );
    Map<String, String> next() =>
        workspace.newAgentSetup(workspace.projectAt(app)).settings;
    expect(next()['permission'], 'default');
    final model = next()['model'];
    final other = mine.session.models!.options.lastWhere((o) => o.id != model);

    await call('session_new', {
      'text': 'lint',
      'title': 'Lint',
      'model': other.id,
    }, from: boss.id);
    final started = workspace.threads.firstWhere((t) => t.title == 'Lint');
    await settle(started);
    expect(
      started.session.selected(KernelChoiceKind.permission),
      'bypassPermissions',
    );
    expect(started.session.selected(KernelChoiceKind.model), other.id);
    expect(next()['permission'], 'default');
    expect(next()['model'], model);
  });

  test('a model picked by its id, another refused with those there are; '
      'a worktree on a branch of its own', () async {
    final boss = await lead();
    expect(
      await call('session_new', {'text': 'x', 'model': 'gpt-0'}, from: boss.id),
      allOf(contains('No model "gpt-0"'), contains('sonnet')),
    );
    final quick = started(
      await call('session_new', {
        'text': 'a look (quick)',
        'model': 'sonnet',
      }, from: boss.id),
    );
    expect(quick.session.selected(KernelChoiceKind.model), 'sonnet');
    // Those there are, as the user picks them; it says which it is on.
    expect(
      await call('session_models', const {}, from: boss.id),
      allOf(contains('sonnet | Sonnet 5'), contains('haiku | Haiku 4.5')),
    );
    expect(
      await call('session_list', const {}, from: boss.id),
      contains('Sonnet 5 (sonnet)'),
    );
    // Moved to another with what it is sent.
    await until(() => fromAgents(boss).isNotEmpty);
    await settle(quick);
    expect(
      await call('session_send', {
        'session': SessionTools.idOf(quick),
        'text': 'another look (quick)',
        'model': 'haiku',
      }, from: boss.id),
      startsWith('Sent'),
    );
    expect(quick.session.selected(KernelChoiceKind.model), 'haiku');

    Future<void> git(List<String> arguments) async {
      final result = await Process.run('git', arguments, workingDirectory: app);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    await git(['init', '-q']);
    await git([
      '-c',
      'user.name=t',
      '-c',
      'user.email=t@t',
      'commit',
      '-q',
      '--allow-empty',
      '-m',
      'first',
    ]);
    final worktree = '$app-fix-login';
    addTearDown(() {
      if (Directory(worktree).existsSync()) {
        Directory(worktree).deleteSync(recursive: true);
      }
    });
    final answer = await call('session_new', {
      'text': 'fix the login (quick)',
      'worktree': 'fix/login',
    }, from: boss.id);
    expect(
      answer,
      contains('It works in $worktree, on the new branch fix/login.'),
    );
    expect(Directory(worktree).existsSync(), isTrue);
    final fixing = started(answer);
    await until(() => fromAgents(fixing).isNotEmpty);
    expect(
      fromAgents(fixing).single.$2,
      startsWith('Work in $worktree (branch fix/login'),
    );
  });

  test('turned off, an agent at work can no longer act on the others, '
      'and those it handed work report nothing', () async {
    final boss = await lead();
    final tests = started(
      await call('session_new', {'text': 'fix the input'}, from: boss.id),
    );
    await until(() => tests.session.isStreaming);
    on = false;
    expect(
      await call('session_list', const {}, from: boss.id),
      'No tool session_list.',
    );
    // Its turn over: not told.
    await settle(tests);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(fromAgents(boss), isEmpty);
  });

  test('one the user stopped reports back as stopped, not done; its strip '
      'says so, and not of the archived', () async {
    final links = WorkspaceSessionLinks(workspace, onOpen: (_) {});
    addTearDown(links.dispose);
    final boss = await lead();
    final tests = started(
      await call('session_new', {
        'text': 'long running task',
        'title': 'Tests',
      }, from: boss.id),
    );
    final docs = started(
      await call('session_new', {
        'text': 'the docs (quick)',
        'title': 'Docs',
      }, from: boss.id),
    );
    final handed = links.handedFrom(boss.session);
    Map<String, HandedStatus> standing() => {
      for (final one in handed.value) one.title: one.status,
    };
    await until(() => fromAgents(boss).isNotEmpty);
    expect(standing(), {'Docs': HandedStatus.done});
    await settle(boss);

    await settle(tests);
    await until(() => fromAgents(boss).length == 2);
    final (from, report) = fromAgents(boss).last;
    expect(from, 'Tests');
    expect(report, startsWith('Stopped before it was done.'));
    expect(standing(), {
      'Docs': HandedStatus.done,
      'Tests': HandedStatus.stopped,
    });
    await settle(boss);
    expect(
      await call('session_wait', {
        'session': SessionTools.idOf(tests),
        'seconds': 10,
      }, from: boss.id),
      startsWith(
        '${SessionTools.idOf(tests)} ("Tests") was stopped before it was done.',
      ),
    );

    workspace.setArchived(docs, true);
    expect(standing().keys, ['Tests']);

    // Set to it again, and done.
    await call('session_send', {
      'session': SessionTools.idOf(tests),
      'text': 'go on (quick)',
    }, from: boss.id);
    await until(() => standing()['Tests'] == HandedStatus.done);
  });

  testWidgets('one is stopped from the strip, one at nothing let be', (
    tester,
  ) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    await tester.runAsync(() async {
      final links = WorkspaceSessionLinks(workspace, onOpen: (_) {});
      final boss = await lead();
      final tests = started(
        await call('session_new', {
          'text': 'long running task',
          'title': 'Tests',
        }, from: boss.id),
      );
      await until(
        () => tests.session.sessionId != null && tests.session.isStreaming,
      );
      final id = SessionTools.idOf(tests);
      expect(links.statusOf(id), HandedStatus.running);
      if (context.mounted) await links.stop(context, id);
      await until(() => !tests.session.isStreaming);
      expect(links.statusOf(id), HandedStatus.stopped);

      // Its lead takes the report up; it is not stopped once more.
      await until(() => fromAgents(boss).isNotEmpty);
      final ended = tests.session.lastTurnEndSeq;
      if (context.mounted) await links.stop(context, id);
      expect(tests.session.lastTurnEndSeq, ended);
      await settle(boss);
      links.dispose();
    });
  });

  test('one written to does not count the one that wrote to it as handed '
      'work, till it hands it some', () async {
    final boss = await lead();
    final tests = workspace.startAgent(workspace.projectAt(app));
    workspace.rename(tests, 'Tests');
    tests.session.send(const ComposerMessage(text: 'run the tests'));
    await settle(tests);
    await call('session_send', {
      'session': SessionTools.idOf(tests),
      'text': 'and lint (quick)',
    }, from: boss.id);
    await until(() => fromAgents(tests).isNotEmpty);
    expect(workspace.parentOf(tests), isNull);
    expect(SessionTools.handedFrom(tests.session, workspace), isEmpty);
  });

  test('session_rename updates another conversation without waking or interrupting it', () async {
    final boss = await lead();
    final worker = started(
      await call('session_new', {
        'title': 'Initial Name',
        'text': 'long running task',
      }, from: boss.id),
    );
    await until(
      () => worker.session.sessionId != null && worker.session.isStreaming,
    );
    final workerId = SessionTools.idOf(worker);
    final launchesBefore = launches.length;

    // Rename while running: does not stop or queue a message.
    final renamed = await call('session_rename', {
      'session': workerId,
      'title': '  Auth Refactor  ',
    }, from: boss.id);
    expect(
      renamed,
      'Renamed $workerId from "Initial Name" to "Auth Refactor".',
    );
    expect(worker.title, 'Auth Refactor');
    expect(worker.session.isStreaming, isTrue);
    expect(worker.session.queued, isEmpty);
    expect(launches, hasLength(launchesBefore));

    // Reflected in session_list right away.
    final listed = await call('session_list', const {}, from: boss.id);
    expect(listed, contains('$workerId | app | Auth Refactor | running'));

    // Same name again is a clean no-op.
    expect(
      await call('session_rename', {
        'session': workerId,
        'title': 'Auth Refactor',
      }, from: boss.id),
      'Already named "Auth Refactor".',
    );

    // Idle conversation can be renamed without waking it.
    await settle(worker);
    final afterSettle = launches.length;
    expect(
      await call('session_rename', {
        'session': workerId,
        'title': 'Auth Refactor Done',
      }, from: boss.id),
      'Renamed $workerId from "Auth Refactor" to "Auth Refactor Done".',
    );
    expect(worker.title, 'Auth Refactor Done');
    expect(launches, hasLength(afterSettle));

    // Empty title and self-rename are rejected.
    expect(
      await call('session_rename', {
        'session': workerId,
        'title': '   ',
      }, from: boss.id),
      contains('title is empty'),
    );
    expect(
      await call('session_rename', {
        'session': SessionTools.idOf(boss),
        'title': 'Nope',
      }, from: boss.id),
      contains('That is this conversation.'),
    );
  });

  test(
    'session_new nests child under caller (same or cross-project, one level '
    'deep) and persists once its id arrives',
    () async {
      final otherRoot = Directory.systemTemp
          .createTempSync('session-tools-other')
          .resolveSymbolicLinksSync();
      addTearDown(() => Directory(otherRoot).deleteSync(recursive: true));
      final otherDir = p.join(otherRoot, 'other');
      Directory(otherDir).createSync();
      await workspace.openFolder(otherDir);
      final other = workspace.projectAt(otherDir);

      final boss = await lead();
      final childAnswer = await call('session_new', {
        'text': 'child task (quick)',
        'title': 'Child',
      }, from: boss.id);
      final child = started(childAnswer);
      // Nested immediately, even before its session id is assigned.
      expect(workspace.parentOf(child), same(boss));
      expect(workspace.asidesOf(boss), contains(same(child)));
      expect(workspace.asidesAt(boss), isEmpty);

      await until(() => child.id != null);
      expect(workspace.parentOf(child), same(boss));
      expect(workspace.asidesByParent[boss], contains(same(child)));

      // Cross-project child also nests under the same parent.
      final crossAnswer = await call('session_new', {
        'text': 'cross project task (quick)',
        'project': 'other',
        'title': 'Cross',
      }, from: boss.id);
      final cross = started(crossAnswer);
      expect(cross.project, other);
      expect(workspace.parentOf(cross), same(boss));

      // Child started by a child stays one level deep under the root parent.
      final grandAnswer = await call('session_new', {
        'text': 'grandchild task (quick)',
        'title': 'Grand',
      }, from: child.id);
      final grand = started(grandAnswer);
      expect(workspace.parentOf(grand), same(boss));
      expect(workspace.asidesOf(boss), [same(child), same(cross), same(grand)]);

      // Detaching promotes it back to a top-level conversation.
      workspace.detach(cross);
      expect(workspace.parentOf(cross), isNull);
      expect(workspace.asidesOf(boss), [same(child), same(grand)]);
    },
  );
}

/// The mock's, each launch under a session id of its own. A message with
/// "(quick)" in it is answered at once, [_quickReply]; one with "(ask)",
/// with a question for the user at once: not the mock's long run.
class _OwnSession implements ClaudeCodeTransport {
  _OwnSession(this._inner, this._id) {
    _inner.messages.listen(_out.add, onDone: _out.close);
  }

  final ClaudeCodeTransport _inner;
  final String _id;
  final _out = StreamController<Map<String, Object?>>.broadcast();

  /// A quick turn under way.
  bool _running = false;
  int _count = 0;

  @override
  Stream<Map<String, Object?>> get messages => _out.stream.map(
    (message) => message.containsKey('session_id')
        ? {...message, 'session_id': _id}
        : message,
  );

  void _emit(Map<String, Object?> message) {
    if (!_out.isClosed) _out.add({...message, 'session_id': _id});
  }

  @override
  void write(Map<String, Object?> message) {
    final text = switch (message) {
      {'type': 'user', 'message': {'content': final List<Object?> content}} =>
        content.whereType<Map<Object?, Object?>>().map((b) => b['text']).join(),
      _ => '',
    };
    if (text.contains('(quick)') || text.contains('(ask)')) {
      final uuid = message['uuid'] as String;
      _running = true;
      _emit({'type': 'system', 'subtype': 'init', 'model': 'claude-opus-5-5'});
      _emit({...message, 'isReplay': true});
      _emit({
        'type': 'command_lifecycle',
        'command_uuid': uuid,
        'state': 'started',
      });
      if (text.contains('(ask)')) {
        final id = 'toolu_q${++_count}';
        final input = {
          'questions': [
            {
              'question': 'Which one?',
              'header': 'Pick',
              'options': [
                {'label': 'This', 'description': ''},
                {'label': 'That', 'description': ''},
              ],
              'multiSelect': false,
            },
          ],
        };
        _emit({
          'type': 'assistant',
          'message': {
            'id': 'msg_q$_count',
            'role': 'assistant',
            'content': [
              {
                'type': 'tool_use',
                'id': id,
                'name': 'AskUserQuestion',
                'input': input,
              },
            ],
          },
          'parent_tool_use_id': null,
        });
        _emit({
          'type': 'control_request',
          'request_id': 'perm_q$_count',
          'request': {
            'subtype': 'can_use_tool',
            'tool_name': 'AskUserQuestion',
            'input': input,
            'tool_use_id': id,
            'requires_user_interaction': true,
          },
        });
        return;
      }
      Timer(const Duration(milliseconds: 100), () {
        if (!_running) return;
        _running = false;
        _emit({
          'type': 'assistant',
          'message': {
            'id': 'msg_q${++_count}',
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': _quickReply},
            ],
          },
          'parent_tool_use_id': null,
        });
        _result();
      });
      return;
    }
    if (message
        case {
          'type': 'control_request',
          'request_id': final String id,
          'request': {'subtype': 'interrupt'},
        }
        when _running) {
      _running = false;
      _emit({
        'type': 'control_response',
        'response': {'subtype': 'success', 'request_id': id, 'response': {}},
      });
      _result(error: true);
      return;
    }
    _inner.write(message);
  }

  void _result({bool error = false}) => _emit({
    'type': 'result',
    'subtype': error ? 'error_during_execution' : 'success',
    'is_error': false,
    'total_cost_usd': 0.01,
    'usage': {'input_tokens': 10, 'output_tokens': 10},
  });

  @override
  void close() => _inner.close();

  @override
  Future<void> get exited => _inner.exited;
}

const _quickReply = 'All looked at.\n\nThe tests pass, and the docs are fine.';
