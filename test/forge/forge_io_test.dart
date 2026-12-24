import 'dart:io';

import 'package:baocode/forge/forge_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'Git remote lookup respects conditional includes from a subfolder',
    () async {
      final dir = await Directory.systemTemp.createTemp('forge repo ');
      addTearDown(() => dir.delete(recursive: true));
      final init = await Process.run('git', [
        'init',
        '-b',
        'topic',
      ], workingDirectory: dir.path);
      expect(init.exitCode, 0, reason: '${init.stderr}');
      final git = p.join(dir.path, '.git');
      await File(p.join(git, 'config')).writeAsString(
        '\n[remote "upstream"]\n  url = https://example.org/main.git\n'
        '[includeIf "onbranch:topic"]\n  path = local.conf\n',
        mode: FileMode.append,
      );
      await File(p.join(git, 'local.conf')).writeAsString(
        '[remote "origin"]\n  url = https://example.org/fork.git\n',
      );
      final child = await Directory(p.join(dir.path, 'child')).create();
      expect(await gitRemoteUrls(child.path), [
        'https://example.org/fork.git',
        'https://example.org/main.git',
      ]);
    },
  );
}
