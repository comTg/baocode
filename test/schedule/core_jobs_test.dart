import 'dart:convert';
import 'dart:io';

import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/schedule/core_jobs.dart';
import 'package:baocode/schedule/task_lock.dart';
import 'package:baocode/schedule/task_scheduler.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory folder;
  late Workspace workspace;
  late _Store store;
  late TaskScheduler tasks;

  File file() => File(p.join(folder.path, '.claude', 'scheduled_tasks.json'));

  void keep(List<Map<String, Object?>> jobs) {
    file()
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(jsonEncode({'tasks': jobs}));
  }

  Map<String, Object?> job(
    String prompt, {
    String cron = '0 9 * * *',
    bool recurring = true,
    Duration ago = const Duration(days: 1),
  }) => {
    'id': 'x',
    'cron': cron,
    'prompt': prompt,
    'recurring': recurring,
    'createdAt': DateTime.now().subtract(ago).millisecondsSinceEpoch,
  };

  setUp(() {
    folder = Directory.systemTemp.createTempSync('core-jobs');
    workspace = Workspace(
      kernels: [MockKernels.claudeCode],
      projects: [Project('app', folder.path)],
    );
    store = _Store();
    tasks = TaskScheduler(store: store);
  });

  tearDown(() {
    tasks.dispose();
    workspace.dispose();
    folder.deleteSync(recursive: true);
  });

  test('those kept in the project are taken on, and not left there to run '
      'twice', () async {
    keep([
      job('Morning report\nin short'),
      // A minute from when it was made, a day ago: missed, made up for.
      job('Remind me', cron: '* * * * *', recurring: false),
      job('Ended', ago: const Duration(days: 8)),
      job('Broken', cron: 'nope'),
    ]);
    expect(await takeOverCoreJobs(tasks, workspace, folder.path), isTrue);
    final [report, remind] = tasks.tasks;
    expect(report.name, 'Morning report');
    expect(report.prompt, 'Morning report\nin short');
    expect(report.time.toJson(), {'cron': '0 9 * * *'});
    expect(report.project, folder.path);
    expect(report.session, isNull);
    expect(report.nextAt!.isAfter(DateTime.now()), isTrue);
    expect(report.settings['permission'], anyOf('auto', 'dontAsk'));
    expect(remind.nextAt!.isBefore(DateTime.now()), isTrue);
    expect(jsonDecode(file().readAsStringSync()), {'tasks': <Object?>[]});
    expect((store.preferences['tasks']! as List), hasLength(2));

    // Again, with none there.
    expect(await takeOverCoreJobs(tasks, workspace, folder.path), isTrue);
    expect(tasks.tasks, hasLength(2));
  });

  test('none kept, a file of none, or one not to be read: the app\'s all '
      'the same', () async {
    expect(await takeOverCoreJobs(tasks, workspace, folder.path), isTrue);
    keep([]);
    expect(await takeOverCoreJobs(tasks, workspace, folder.path), isTrue);
    file().writeAsStringSync('not json');
    expect(await takeOverCoreJobs(tasks, workspace, folder.path), isTrue);
    expect(file().readAsStringSync(), 'not json');
    expect(tasks.tasks, isEmpty);
  });

  test('left to the core where the app could not keep them, runs none, or '
      'for its own agents', () async {
    keep([job('Report')]);
    final before = file().readAsStringSync();
    await tasks.load();
    store.fails = true;
    expect(await takeOverCoreJobs(tasks, workspace, folder.path), isFalse);
    expect(tasks.tasks, isEmpty);
    store.fails = false;

    final aside = TaskScheduler(
      store: MemoryPreferenceStore(),
      lock: _TakenLock(),
    );
    addTearDown(aside.dispose);
    expect(await takeOverCoreJobs(aside, workspace, folder.path), isFalse);

    workspace.appFolderRoot = folder.path;
    expect(await takeOverCoreJobs(tasks, workspace, folder.path), isFalse);
    expect(file().readAsStringSync(), before);
  });
}

class _Store extends MemoryPreferenceStore {
  bool fails = false;

  @override
  Future<void> write(Map<String, Object?> preferences) async {
    if (fails) throw StateError('disk full');
    await super.write(preferences);
  }
}

class _TakenLock implements TaskLock {
  @override
  Future<bool> acquire() async => false;

  @override
  Future<void> release() async {}
}
