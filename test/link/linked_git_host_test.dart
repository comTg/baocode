import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_link/bao_link.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/link/linked_git_host.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _Kernel extends Fake implements AgentKernel {
  _Kernel(this.descriptor, this.events);

  @override
  final KernelDescriptor descriptor;

  @override
  final Stream<KernelEvent> events;

  @override
  String? get sessionId => null;

  @override
  void cancel() {}

  @override
  void dispose() {}
}

Future<ProcessResult> _git(
  String cwd,
  List<String> args, {
  int exitCode = 0,
}) async {
  final result = await Process.run('git', args, workingDirectory: cwd);
  expect(result.exitCode, exitCode, reason: 'git $args: ${result.stderr}');
  return result;
}

Future<void> _init(String root) async {
  await Directory(root).create(recursive: true);
  await _git(root, ['init', '-b', 'main']);
  await _git(root, ['config', 'user.name', 'Git Test']);
  await _git(root, ['config', 'user.email', 'git-test@example.invalid']);
  await _git(root, ['config', 'core.autocrlf', 'false']);
  await _git(root, ['config', 'commit.gpgsign', 'false']);
}

File _file(String root, String path) => File(p.join(root, path));

Future<void> _write(String root, String path, String contents) async {
  final file = _file(root, path);
  await file.parent.create(recursive: true);
  await file.writeAsString(contents);
}

Future<void> _commit(String root) async {
  await _git(root, ['add', '--all']);
  await _git(root, ['commit', '-m', 'Snapshot']);
}

List<Map<String, Object?>> _repositories(Map<String, Object?> status) =>
    (status['repositories'] as List).cast<Map<String, Object?>>();

List<Map<String, Object?>> _changes(Map<String, Object?> repository) =>
    (repository['changes'] as List).cast<Map<String, Object?>>();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late String root;
  late Workspace workspace;
  late AgentThread thread;
  late StreamController<KernelEvent> events;

  void open(String folder) {
    events = StreamController<KernelEvent>.broadcast(sync: true);
    addTearDown(events.close);
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'test',
      label: 'Test',
      icon: Icons.abc,
      description: '',
      create: (_) => _Kernel(descriptor, events.stream),
    );
    final project = Project.at(folder);
    workspace = Workspace(projects: [project], kernels: [descriptor]);
    addTearDown(workspace.dispose);
    thread = workspace.startAgent(project);
  }

  Future<Map<String, Object?>> status() async =>
      _repositories(await linkedGitStatus(workspace, thread)).single;

  Future<Map<String, Object?>> diff(
    Map<String, Object?> repo,
    String path,
    String group,
  ) => linkedGitDiff(
    workspace,
    thread,
    repository: repo['id'] as String,
    path: path,
    group: group,
  );

  void workAt(String folder, int seq) => events.add(
    ItemUpserted(
      seq,
      'work-$seq',
      TerminalItem(command: 'cd "$folder" && ls', output: ''),
    ),
  );

  final missing = throwsA(
    isA<LinkRemoteException>().having(
      (e) => e.code,
      'code',
      LinkErrors.notFound,
    ),
  );

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('baocode-linked-git-');
    addTearDown(() => temp.delete(recursive: true));
    root = p.join(temp.path, 'primary');
    await _init(root);
  });

  test(
    'reads HEAD, index and working tree separately, including empty sides',
    () async {
      await _write(root, 'nested/name with spaces.txt', 'head\n');
      await _write(root, 'staged-delete.txt', 'old staged\n');
      await _write(root, 'unstaged-delete.txt', 'old unstaged\n');
      await _write(root, 'ignored/.gitignore', '*\n');
      await _commit(root);
      await _write(root, 'nested/name with spaces.txt', 'indexed\n');
      await _write(root, 'staged-add.txt', 'staged new\n');
      await _file(root, 'staged-delete.txt').delete();
      await _git(root, ['add', '--all']);
      await _write(root, 'nested/name with spaces.txt', 'working\n');
      await _file(root, 'unstaged-delete.txt').delete();
      await _write(root, 'untracked.txt', 'new\n');
      await _write(root, 'ignored/secret.txt', 'ignored\n');
      final before = await _file(root, '.git/index').readAsBytes();
      open(root);

      final repo = await status();
      expect(repo['label'], 'primary');
      expect(repo['branch'], 'main');
      expect(repo['id'], isNot(contains(temp.path)));
      expect(
        _changes(repo),
        unorderedEquals([
          {
            'path': 'nested/name with spaces.txt',
            'group': 'staged',
            'status': 'M',
          },
          {
            'path': 'nested/name with spaces.txt',
            'group': 'unstaged',
            'status': 'M',
          },
          {'path': 'staged-add.txt', 'group': 'staged', 'status': 'A'},
          {'path': 'staged-delete.txt', 'group': 'staged', 'status': 'D'},
          {'path': 'unstaged-delete.txt', 'group': 'unstaged', 'status': 'D'},
          {'path': 'untracked.txt', 'group': 'untracked', 'status': '?'},
        ]),
      );
      expect(await diff(repo, 'nested/name with spaces.txt', 'staged'), {
        'original': 'head\n',
        'modified': 'indexed\n',
      });
      expect(await diff(repo, 'nested/name with spaces.txt', 'unstaged'), {
        'original': 'indexed\n',
        'modified': 'working\n',
      });
      expect(await diff(repo, 'staged-add.txt', 'staged'), {
        'original': '',
        'modified': 'staged new\n',
      });
      expect(await diff(repo, 'staged-delete.txt', 'staged'), {
        'original': 'old staged\n',
        'modified': '',
      });
      expect(await diff(repo, 'unstaged-delete.txt', 'unstaged'), {
        'original': 'old unstaged\n',
        'modified': '',
      });
      expect(await diff(repo, 'untracked.txt', 'untracked'), {
        'original': '',
        'modified': 'new\n',
      });
      await expectLater(diff(repo, 'untracked.txt', 'staged'), missing);
      await expectLater(diff(repo, 'ignored/secret.txt', 'untracked'), missing);
      await expectLater(diff(repo, './untracked.txt', 'untracked'), missing);
      await expectLater(diff(repo, '../untracked.txt', 'untracked'), missing);
      await expectLater(
        diff(repo, _file(root, 'untracked.txt').path, 'untracked'),
        missing,
      );
      await expectLater(diff(repo, 'untracked.txt', 'HEAD'), missing);
      await expectLater(
        diff({'id': root}, 'untracked.txt', 'untracked'),
        missing,
      );
      await _file(root, 'untracked.txt').delete();
      await expectLater(diff(repo, 'untracked.txt', 'untracked'), missing);
      expect(await _file(root, '.git/index').readAsBytes(), before);
    },
  );

  test(
    'reads an unborn branch and detects binary and oversized sides',
    () async {
      await _write(root, 'first.txt', 'first');
      await _file(root, 'zero.bin').writeAsBytes([0, 1]);
      await _file(root, 'invalid.bin').writeAsBytes([255]);
      await _write(root, 'large.bin', 'a' * LinkLimits.file);
      await _git(root, ['add', '--all']);
      await _file(root, 'untracked.bin').writeAsBytes([255]);
      await _write(root, 'large.txt', 'a' * LinkLimits.file);
      open(root);
      final repo = await status();
      expect(repo['branch'], 'main');
      expect(await diff(repo, 'first.txt', 'staged'), {
        'original': '',
        'modified': 'first',
      });
      expect(await diff(repo, 'zero.bin', 'staged'), {'binary': true});
      expect(await diff(repo, 'invalid.bin', 'staged'), {'binary': true});
      expect(await diff(repo, 'untracked.bin', 'untracked'), {'binary': true});
      expect(await diff(repo, 'large.bin', 'staged'), {'tooLarge': true});
      expect(await diff(repo, 'large.txt', 'untracked'), {'tooLarge': true});
    },
  );

  test(
    'shows staged renames and uses the original blob only within scope',
    () async {
      await _write(root, 'scope/old.txt', 'head');
      await _write(root, 'outside.txt', 'private');
      await _commit(root);
      await _git(root, ['mv', 'scope/old.txt', 'scope/new.txt']);
      await _git(root, ['mv', 'outside.txt', 'scope/arrived.txt']);
      open(p.join(root, 'scope'));
      final repo = await status();
      expect(
        _changes(repo).where((row) => row['path'] == 'scope/new.txt').single,
        {
          'path': 'scope/new.txt',
          'oldPath': 'scope/old.txt',
          'group': 'staged',
          'status': 'R',
        },
      );
      expect(await diff(repo, 'scope/new.txt', 'staged'), {
        'original': 'head',
        'modified': 'head',
      });
      expect(await diff(repo, 'scope/arrived.txt', 'staged'), {
        'original': '',
        'modified': 'private',
      });
      await expectLater(diff(repo, 'outside.txt', 'staged'), missing);
    },
  );

  test('compares conflicts with the ours stage and the working file', () async {
    await _write(root, 'conflict.txt', 'base\n');
    await _commit(root);
    await _git(root, ['checkout', '-b', 'other']);
    await _write(root, 'conflict.txt', 'theirs\n');
    await _commit(root);
    await _git(root, ['checkout', 'main']);
    await _write(root, 'conflict.txt', 'ours\n');
    await _commit(root);
    await _git(root, ['merge', 'other'], exitCode: 1);
    open(root);

    final repo = await status();
    expect(_changes(repo), [
      {'path': 'conflict.txt', 'group': 'conflict', 'status': 'UU'},
    ]);
    final contents = await _file(root, 'conflict.txt').readAsString();
    expect(contents, contains('<<<<<<<'));
    expect(await diff(repo, 'conflict.txt', 'conflict'), {
      'original': 'ours\n',
      'modified': contents,
    });
    await expectLater(diff(repo, 'conflict.txt', 'staged'), missing);
  });

  test(
    'uses registered folders and selects only a registered Git worktree',
    () async {
      await _write(root, 'file.txt', 'main head');
      await _commit(root);
      await _write(root, 'file.txt', 'main working');
      final sibling = p.join(temp.path, 'worktree');
      await _git(root, ['worktree', 'add', '-b', 'linked', sibling]);
      await _write(sibling, 'file.txt', 'linked working');
      final added = p.join(temp.path, 'registered');
      final unrelated = p.join(temp.path, 'unrelated');
      await _init(added);
      await _init(unrelated);
      await _write(added, 'added.txt', 'registered');
      await _write(unrelated, 'hidden.txt', 'unrelated');

      open(root);
      final mainRepo = await status();
      workspace.setAddedFolders(root, [added]);
      workAt(unrelated, 1);
      expect(
        _repositories(await linkedGitStatus(workspace, thread))
            .map((repo) => repo['label']),
        ['primary', 'registered'],
      );
      workAt(sibling, 2);
      final repos = _repositories(await linkedGitStatus(workspace, thread));
      expect(repos.map((repo) => repo['label']), ['worktree', 'registered']);
      expect(repos.first['branch'], 'linked');
      expect(await diff(repos.first, 'file.txt', 'unstaged'), {
        'original': 'main head',
        'modified': 'linked working',
      });
      expect(await diff(repos.last, 'added.txt', 'untracked'), {
        'original': '',
        'modified': 'registered',
      });
      await expectLater(diff(mainRepo, 'file.txt', 'unstaged'), missing);
      workspace.setAddedFolders(root, []);
      await expectLater(diff(repos.last, 'added.txt', 'untracked'), missing);
    },
  );

  test(
    'refuses working-tree symlinks, but never dereferences an index blob',
    () async {
      final secret = _file(temp.path, 'secret.txt');
      await secret.writeAsString('secret content');
      final link = Link(p.join(root, 'linked.txt'));
      await link.create(secret.path);
      open(root);
      final repo = await status();
      expect(
        _changes(repo),
        contains(
          equals({'path': 'linked.txt', 'group': 'untracked', 'status': '?'}),
        ),
      );
      await expectLater(diff(repo, 'linked.txt', 'untracked'), missing);
      await _git(root, ['add', 'linked.txt']);
      final contents = await diff(repo, 'linked.txt', 'staged');
      expect(contents['modified'], secret.path);
      expect(contents['modified'], isNot(contains('secret content')));
    },
    skip: Platform.isWindows
        ? 'Creating symlinks can require special privileges'
        : false,
  );

  test('does not execute configured Git clean filters during status', () async {
    await _write(root, '.gitattributes', '*.txt filter=marker\n');
    await _write(root, 'file.txt', 'first');
    await _commit(root);
    await _git(root, [
      'config',
      'filter.marker.clean',
      'tee marker-created.txt',
    ]);
    await _git(root, ['config', 'filter.marker.required', 'true']);
    await _write(
      root,
      'file.txt',
      'other',
    ); // Same size: Git must compare content.
    open(root);
    final repo = await status();
    expect(await diff(repo, 'file.txt', 'unstaged'), {
      'original': 'first',
      'modified': 'other',
    });
    expect(await _file(root, 'marker-created.txt').exists(), false);
  });

  test('caps status rows and JSON bytes', () async {
    final folder = await Directory(p.join(root, 'changes')).create();
    for (var i = 0; i < 1600; i++) {
      _file(folder.path, '${i.toString().padLeft(4, '0')}.txt').createSync();
    }
    open(root);
    final repo = await status();
    expect(repo['truncated'], true);
    expect(_changes(repo), hasLength(1500));
    expect(utf8.encode(jsonEncode(repo)).length, lessThan(LinkLimits.file));
  });
}
