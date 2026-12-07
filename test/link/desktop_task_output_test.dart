import 'dart:io';

import 'package:bao_link/bao_link.dart';
import 'package:baocode/ide/file_service.dart';
import 'package:baocode/link/desktop_task_output.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'returns a bounded log tail without cutting a UTF-8 character',
    () async {
      final root = await Directory.systemTemp.createTemp('bao-task-log-');
      addTearDown(() => root.delete(recursive: true));
      final file = File(p.join(root.path, 'test.log'));
      final files = IdeFileService(root.path);
      expect(await desktopTaskTail(files, file.path), (
        text: '',
        truncated: false,
      ));
      await file.writeAsString('小日志\n');
      expect(await desktopTaskTail(files, file.path), (
        text: '小日志\n',
        truncated: false,
      ));

      final suffix = 'x' * (LinkLimits.output - 1);
      await file.writeAsString('discarded 文$suffix');
      expect(await desktopTaskTail(files, file.path), (
        text: suffix,
        truncated: true,
      ));
    },
  );
}
