import 'dart:convert';
import 'dart:io';

import 'package:baocode/schedule/task_lock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Another copy of the app, as far as the lock goes: holds it till killed.
const _other = '''
import 'dart:io';

Future<void> main(List<String> args) async {
  final file = await File(args.single).open(mode: FileMode.append);
  await file.lock();
  print('held');
  await stdin.drain<void>();
  await file.close();
}
''';

void main() {
  test(
    'held by one process at a time, and let go of as it is killed',
    () async {
      // The SDK's, beside the engine these tests run on.
      final cache = Platform.resolvedExecutable
          .split('${p.separator}artifacts${p.separator}')
          .first;
      final dart = p.join(
        cache,
        'dart-sdk',
        'bin',
        Platform.isWindows ? 'dart.exe' : 'dart',
      );
      if (!File(dart).existsSync()) return markTestSkipped('No dart at $dart');
      final folder = Directory.systemTemp.createTempSync('task-lock');
      addTearDown(() => folder.deleteSync(recursive: true));
      final path = p.join(folder.path, 'state', 'tasks.lock');
      final script = File(p.join(folder.path, 'other.dart'))
        ..writeAsStringSync(_other);

      final lock = FileTaskLock(path);
      addTearDown(lock.release);
      expect(await lock.acquire(), isTrue);
      expect(await lock.acquire(), isTrue);
      await lock.release();

      final other = await Process.start(dart, [script.path, path]);
      addTearDown(other.kill);
      await other.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((line) => line == 'held');
      expect(await lock.acquire(), isFalse);
      other.kill(ProcessSignal.sigkill);
      await other.exitCode;
      expect(await lock.acquire(), isTrue);
    },
  );
}
