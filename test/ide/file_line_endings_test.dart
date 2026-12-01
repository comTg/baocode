import 'dart:io';

import 'package:baocode/ide/file_service.dart';
import 'package:baocode/ide/git/scm_host.dart';
import 'package:baocode/ide/ide_status_bar.dart' show ideEolEdits, ideEolLabel;
import 'package:baocode/ide/ide_workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tempDir;

  setUp(() => tempDir = Directory.systemTemp.createTempSync('line-endings-'));
  tearDown(() => tempDir.deleteSync(recursive: true));

  test(
    'persists LF <-> CRLF line ending changes across save and reload',
    () async {
      final filePath = p.join(tempDir.path, 'main.go');
      const lfText = 'package main\n\nfunc main() {}\n';
      const crlfText = 'package main\r\n\r\nfunc main() {}\r\n';
      File(filePath).writeAsStringSync(lfText);

      final files = IdeFileService(tempDir.path);
      final workspace = IdeWorkspace(tempDir.path, files: files);
      addTearDown(workspace.dispose);

      await workspace.open(filePath);
      final doc = workspace.active!;
      expect(ideEolLabel(doc.model.snapshot), 'LF');

      // Switch LF -> CRLF without editing content, then save and reload.
      expect(
        doc.model.applyOffsetEdits(ideEolEdits(doc.model.snapshot, '\r\n')),
        isTrue,
      );
      expect(ideEolLabel(doc.model.snapshot), 'CRLF');
      expect(doc.dirty, isTrue);

      await workspace.save(doc);
      expect(doc.dirty, isFalse);
      expect(File(filePath).readAsStringSync(), crlfText);

      await workspace.reload([filePath]);
      expect(doc.text, crlfText);
      expect(ideEolLabel(doc.model.snapshot), 'CRLF');

      // Switch CRLF -> LF along with a text edit, then save and reload.
      const editedLf = 'package main\n\nfunc main() { println("ok") }\n';
      workspace.edit(filePath, editedLf);
      await workspace.save(doc);
      expect(File(filePath).readAsStringSync(), editedLf);

      await workspace.reload([filePath]);
      expect(doc.text, editedLf);
      expect(ideEolLabel(doc.model.snapshot), 'LF');
    },
  );

  test(
    'persists mixed line endings normalized to CRLF and detects EOL conflicts',
    () async {
      final filePath = p.join(tempDir.path, 'mixed.txt');
      File(filePath).writeAsStringSync('one\ntwo\r\nthree\n');

      final files = IdeFileService(tempDir.path);
      final workspace = IdeWorkspace(tempDir.path, files: files);
      addTearDown(workspace.dispose);

      await workspace.open(filePath);
      final doc = workspace.active!;
      expect(ideEolLabel(doc.model.snapshot), 'Mixed');

      // Stale expectedText differing only in line endings is a conflict.
      await expectLater(
        files.write(
          filePath,
          'one\r\ntwo\r\nthree\r\n',
          expectedText: 'one\ntwo\nthree\n',
        ),
        throwsA(isA<IdeFileConflictException>()),
      );

      // Normalize to CRLF and save.
      expect(
        doc.model.applyOffsetEdits(ideEolEdits(doc.model.snapshot, '\r\n')),
        isTrue,
      );
      await workspace.save(doc);
      expect(File(filePath).readAsStringSync(), 'one\r\ntwo\r\nthree\r\n');

      await workspace.reload([filePath]);
      expect(ideEolLabel(doc.model.snapshot), 'CRLF');
    },
  );

  test('lines added to a CRLF file end as its own do', () async {
    final filePath = p.join(tempDir.path, '.gitignore');
    File(filePath).writeAsStringSync('build/\r\n*.log');

    await ideAppendLinesToFile(
      IdeFileService(tempDir.path),
      filePath,
      'a.txt\nb.txt',
    );
    expect(
      File(filePath).readAsStringSync(),
      'build/\r\n*.log\r\na.txt\r\nb.txt\r\n',
    );
    expect(ideAppendLines('', 'a.txt'), 'a.txt\n');
  });
}
