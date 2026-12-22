import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/build_macos.dart';

void main() {
  // A create-dmg that notes what it was run with, and fails as the real one
  // does where Finder does not answer: exit code 64, its writable image left.
  group('makeDiskImage', () {
    late Directory folder;
    late File dmg;

    setUp(() {
      folder = Directory.systemTemp.createTempSync('baocode-dmg-');
      dmg = File('${folder.path}/BaoCode-1.0.0-arm64.dmg');
    });
    tearDown(() => folder.deleteSync(recursive: true));

    String createDmg({required bool finderAnswers}) {
      final script = File('${folder.path}/create-dmg')
        ..writeAsStringSync('''
#!/bin/sh
echo "\$*" >> "${folder.path}/runs"
case "\$*" in
  --skip-jenkins*) ;;
  *) if ! $finderAnswers; then
       touch "${folder.path}/rw.123.BaoCode-1.0.0-arm64.dmg"
       exit 64
     fi ;;
esac
echo made > "${dmg.path}"
''');
      Process.runSync('chmod', ['+x', script.path]);
      return script.path;
    }

    List<String> runs() => File('${folder.path}/runs').readAsLinesSync();

    test('its window laid out by Finder', () async {
      dmg.writeAsStringSync('an earlier one');
      final laidOut = await makeDiskImage(createDmg(finderAnswers: true), dmg, [
        '--volname',
        'BaoCode',
      ], layOut: true);
      expect(laidOut, isTrue);
      expect(runs(), ['--volname BaoCode']);
      expect(dmg.readAsStringSync(), 'made\n');
    });

    test('made without where Finder fails to, nothing left behind', () async {
      // Another image's, not this one's to delete.
      final other = File('${folder.path}/rw.9.BaoCode-1.0.0-x64.dmg')
        ..createSync();
      final laidOut = await makeDiskImage(
        createDmg(finderAnswers: false),
        dmg,
        ['--volname', 'BaoCode'],
        layOut: true,
      );
      expect(laidOut, isFalse);
      expect(runs(), ['--volname BaoCode', '--skip-jenkins --volname BaoCode']);
      expect(dmg.readAsStringSync(), 'made\n');
      expect(
        File('${folder.path}/rw.123.BaoCode-1.0.0-arm64.dmg').existsSync(),
        isFalse,
      );
      expect(other.existsSync(), isTrue);
    });

    test('Finder not asked where it failed before', () async {
      final laidOut = await makeDiskImage(
        createDmg(finderAnswers: false),
        dmg,
        ['--volname', 'BaoCode'],
        layOut: false,
      );
      expect(laidOut, isFalse);
      expect(runs(), ['--skip-jenkins --volname BaoCode']);
    });
  }, skip: Platform.isWindows ? 'create-dmg here is a shell script' : false);
}
