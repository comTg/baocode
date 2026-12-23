import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../window/code_args.dart';
import 'app_platform.dart';
import 'login_item.dart';
import 'shell_command_io.dart'
    show ShellCommandRunner, failureSaid, runPowerShell, runShellProcess;

/// macOS's or Windows', where the app has a tray to wait in.
LoginItemInstaller? platformLoginItem() {
  if (AppPlatform.isMacOS) return MacLoginItem();
  if (AppPlatform.isWindows) return WindowsLoginItem();
  return null;
}

/// Windows': the user's `Run` key, as Task Manager's Startup apps lists it.
/// What it turns off there it marks beside, the entry left as it is.
class WindowsLoginItem implements LoginItemInstaller {
  WindowsLoginItem({
    String? executable,
    ShellCommandRunner? run,
    this.runKey = r'Software\Microsoft\Windows\CurrentVersion\Run',
    this.approvedKey = r'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run',
  }) : executable = executable ?? Platform.resolvedExecutable,
       _run = run ?? runShellProcess;

  /// The app started.
  final String executable;
  final String runKey;
  final String approvedKey;
  final ShellCommandRunner _run;

  /// The entry's name; the uninstaller takes it away (tool/baocode.iss).
  static const name = 'BaoCode';

  String get command => '"$executable" ${CodeArgs.backgroundFlag}';

  Map<String, String> get _environment => {
    'BAOCODE_NAME': name,
    'BAOCODE_COMMAND': command,
    'BAOCODE_RUN': runKey,
    'BAOCODE_APPROVED': approvedKey,
  };

  /// The app at its place now: an entry of another copy's is not it.
  @override
  Future<bool> isOn() async {
    final result = await runPowerShell(_run, r'''
$ErrorActionPreference = 'Stop'
$user = [Microsoft.Win32.Registry]::CurrentUser
$run = $user.OpenSubKey($env:BAOCODE_RUN)
$command = if ($run) { $run.GetValue($env:BAOCODE_NAME) }
$approved = $user.OpenSubKey($env:BAOCODE_APPROVED)
# Not of the `if`, which would take the bytes apart.
$mark = $null
if ($approved) { $mark = $approved.GetValue($env:BAOCODE_NAME) }
$off = ($mark -is [byte[]]) -and ($mark.Length -gt 0) -and ($mark[0] -band 1)
[Console]::Out.Write([int](($command -eq $env:BAOCODE_COMMAND) -and -not $off))
''', environment: _environment);
    if (result.exitCode != 0) {
      throw LoginItemException(
        failureSaid(result, 'Could not read the startup apps.'),
      );
    }
    return '${result.stdout}'.trim() == '1';
  }

  @override
  Future<void> install() => _change(r'''
$ErrorActionPreference = 'Stop'
$user = [Microsoft.Win32.Registry]::CurrentUser
$run = $user.CreateSubKey($env:BAOCODE_RUN)
$run.SetValue($env:BAOCODE_NAME, $env:BAOCODE_COMMAND)
$run.Close()
$approved = $user.OpenSubKey($env:BAOCODE_APPROVED, $true)
if ($approved) { $approved.DeleteValue($env:BAOCODE_NAME, $false) }
''');

  @override
  Future<void> uninstall() => _change(r'''
$ErrorActionPreference = 'Stop'
$user = [Microsoft.Win32.Registry]::CurrentUser
foreach ($path in $env:BAOCODE_RUN, $env:BAOCODE_APPROVED) {
  $key = $user.OpenSubKey($path, $true)
  if ($key) { $key.DeleteValue($env:BAOCODE_NAME, $false) }
}
''');

  Future<void> _change(String script) async {
    final result = await runPowerShell(_run, script, environment: _environment);
    if (result.exitCode != 0) {
      throw LoginItemException(
        failureSaid(result, 'Could not change the startup apps.'),
      );
    }
  }
}

/// macOS's: a launch agent of the user's, which has `open` start the app
/// hidden as they sign in. launchd reads it then: there is none to load now.
class MacLoginItem implements LoginItemInstaller {
  MacLoginItem({String? bundle, String? agents})
    : bundle = bundle ?? _bundled(),
      _agents =
          agents ??
          p.join(Platform.environment['HOME'] ?? '', 'Library', 'LaunchAgents');

  /// BaoCode.app.
  final String bundle;
  final String _agents;

  static const label = 'dev.baocode.desktop.login';

  static String _bundled() =>
      p.dirname(p.dirname(p.dirname(Platform.resolvedExecutable)));

  File get _file => File(p.join(_agents, '$label.plist'));

  String get plist {
    final arguments = [
      '/usr/bin/open',
      // Neither in front nor shown.
      '-g',
      '-j',
      bundle,
      '--args',
      CodeArgs.backgroundFlag,
    ];
    const escape = HtmlEscape(HtmlEscapeMode.element);
    return [
      '<?xml version="1.0" encoding="UTF-8"?>',
      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
          '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
      '<plist version="1.0">',
      '<dict>',
      '  <key>Label</key>',
      '  <string>$label</string>',
      '  <key>ProgramArguments</key>',
      '  <array>',
      for (final argument in arguments)
        '    <string>${escape.convert(argument)}</string>',
      '  </array>',
      '  <key>RunAtLoad</key>',
      '  <true/>',
      '</dict>',
      '</plist>',
      '',
    ].join('\n');
  }

  @override
  Future<bool> isOn() async {
    try {
      return await _file.readAsString() == plist;
    } on FileSystemException {
      return false;
    }
  }

  @override
  Future<void> install() async {
    try {
      await _file.parent.create(recursive: true);
      await _file.writeAsString(plist);
    } on FileSystemException catch (error) {
      throw LoginItemException('Could not write ${_file.path}: $error');
    }
  }

  @override
  Future<void> uninstall() async {
    try {
      if (await _file.exists()) await _file.delete();
    } on FileSystemException catch (error) {
      throw LoginItemException('Could not delete ${_file.path}: $error');
    }
  }
}
