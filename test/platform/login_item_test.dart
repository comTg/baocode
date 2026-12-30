import 'dart:convert';
import 'dart:io';

import 'package:baocode/platform/login_item.dart';
import 'package:baocode/platform/login_item_io.dart';
import 'package:baocode/settings/pages/general_page.dart';
import 'package:baocode/settings/pages/settings_widgets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('Windows (the Run key, by PowerShell)', () {
    late List<(String, Map<String, String>)> ran;
    late ProcessResult answer;

    setUp(() {
      ran = [];
      answer = ProcessResult(0, 0, '', '');
    });

    WindowsLoginItem item() {
      Future<ProcessResult> run(
        String executable,
        List<String> arguments, {
        Map<String, String>? environment,
      }) async {
        final bytes = base64Decode(arguments.last);
        ran.add((
          String.fromCharCodes([
            for (var i = 0; i < bytes.length; i += 2)
              bytes[i] | bytes[i + 1] << 8,
          ]),
          environment ?? const {},
        ));
        return answer;
      }

      return WindowsLoginItem(
        executable: r'C:\Users\Li Lei\BaoCode\baocode.exe',
        run: run,
      );
    }

    test('the app, to wait in the tray', () async {
      await item().install();
      final (script, environment) = ran.single;
      expect(
        environment['BAOCODE_COMMAND'],
        r'"C:\Users\Li Lei\BaoCode\baocode.exe" --baocode-background',
      );
      expect(
        environment['BAOCODE_RUN'],
        r'Software\Microsoft\Windows\CurrentVersion\Run',
      );
      // No value of its own in it, whatever the path has.
      expect(script, isNot(contains('Li Lei')));
      // What Task Manager turned off is on again.
      expect(script, contains('DeleteValue'));
    });

    test('on as it answers; a failure told in its words', () async {
      answer = ProcessResult(0, 0, '1', '');
      expect(await item().isOn(), isTrue);
      answer = ProcessResult(0, 0, '0', '');
      expect(await item().isOn(), isFalse);
      answer = ProcessResult(0, 1, '', 'Access is denied.');
      for (final asked in [item().isOn, item().install, item().uninstall]) {
        await expectLater(
          asked(),
          throwsA(
            isA<LoginItemException>().having(
              (e) => e.message,
              'message',
              contains('Access is denied.'),
            ),
          ),
        );
      }
    });
  });

  group('macOS (a launch agent)', () {
    late Directory home;

    setUp(() => home = Directory.systemTemp.createTempSync('login-item'));
    tearDown(() => home.deleteSync(recursive: true));

    MacLoginItem item([String bundle = '/Applications/BaoCode.app']) =>
        MacLoginItem(bundle: bundle, agents: p.join(home.path, 'LaunchAgents'));

    test('written, read, and deleted; another copy\'s is not it', () async {
      expect(await item().isOn(), isFalse);
      await item().uninstall();
      await item().install();
      expect(await item().isOn(), isTrue);
      expect(await item('/Volumes/BaoCode/BaoCode.app').isOn(), isFalse);
      final kept = File(
        p.join(home.path, 'LaunchAgents', 'dev.baocode.desktop.login.plist'),
      ).readAsStringSync();
      expect(
        RegExp('<string>(.*)</string>')
            .allMatches(kept)
            .skip(1)
            .map((match) => match[1]),
        [
          '/usr/bin/open',
          '-g',
          '-j',
          '/Applications/BaoCode.app',
          '--args',
          '--baocode-background',
        ],
      );
      await item().uninstall();
      expect(await item().isOn(), isFalse);
    });

    test('a path is written as XML has it', () {
      expect(
        item('/Users/a & b/BaoCode.app').plist,
        contains('<string>/Users/a &amp; b/BaoCode.app</string>'),
      );
    });

    test('not to be written, it says so', () async {
      File(p.join(home.path, 'LaunchAgents')).writeAsStringSync('');
      await expectLater(item().install(), throwsA(isA<LoginItemException>()));
    });
  });

  group('Settings → General', () {
    Future<SettingsSwitch> pump(WidgetTester tester, _Item item) async {
      tester.view.physicalSize = const Size(1000, 3200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      LoginItem.debugInstaller = item;
      addTearDown(() => LoginItem.debugInstaller = null);
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: GeneralSettingsPage())),
      );
      await tester.pumpAndSettle();
      return _switch(tester);
    }

    testWidgets('the switch is as the system has it, and sets it', (
      tester,
    ) async {
      final item = _Item()..on = true;
      expect((await pump(tester, item)).value, isTrue);
      await tester.ensureVisible(find.text(_label));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_label));
      await tester.pumpAndSettle();
      expect(item.on, isFalse);
      expect(_switch(tester).value, isFalse);
    });

    testWidgets('what failed is told, the switch as it was', (tester) async {
      final item = _Item()..failure = 'Access is denied.';
      await pump(tester, item);
      await tester.ensureVisible(find.text(_label));
      await tester.pumpAndSettle();
      await tester.tap(find.text(_label));
      await tester.pumpAndSettle();
      expect(find.text('Access is denied.'), findsOneWidget);
      expect(_switch(tester).value, isFalse);
    });

    testWidgets('not there where the app cannot be started so', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: GeneralSettingsPage())),
      );
      await tester.pumpAndSettle();
      expect(find.text(_label), findsNothing);
    });
  });
}

const _label = 'Start in the tray at login';

SettingsSwitch _switch(WidgetTester tester) => tester
    .widgetList<SettingsSwitch>(find.byType(SettingsSwitch))
    .firstWhere((widget) => widget.semanticLabel == _label);

class _Item implements LoginItemInstaller {
  bool on = false;
  String? failure;

  @override
  Future<bool> isOn() async => on;

  Future<void> _set(bool to) async {
    if (failure case final failure?) throw LoginItemException(failure);
    on = to;
  }

  @override
  Future<void> install() => _set(true);

  @override
  Future<void> uninstall() => _set(false);
}
