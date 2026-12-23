import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'stay_awake.dart';

StayAwake platformStayAwake() => Platform.isWindows
    ? _WindowsStayAwake()
    : ProcessStayAwake(
        Platform.isMacOS
            // As long as the app is, whatever becomes of it.
            ? ['/usr/bin/caffeinate', '-i', '-w', '$pid']
            : [
                'systemd-inhibit',
                '--what=idle:sleep',
                '--who=BaoCode',
                '--why=A scheduled task is running',
                'tail',
                '--pid=$pid',
                '-f',
                '/dev/null',
              ],
      );

/// Windows': asked of the thread the app runs on, for as long as that is.
class _WindowsStayAwake implements StayAwake {
  static const _continuous = 0x80000000;
  static const _systemRequired = 0x00000001;

  late final int Function(int) _setState = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<Uint32 Function(Uint32), int Function(int)>(
        'SetThreadExecutionState',
      );

  @override
  void start() => _ask(_continuous | _systemRequired);

  @override
  void stop() => _ask(_continuous);

  void _ask(int state) {
    try {
      _setState(state);
    } on Object catch (error) {
      debugPrint('Sleep not held off: $error');
    }
  }
}

/// A command that keeps the computer awake while it runs.
class ProcessStayAwake implements StayAwake {
  ProcessStayAwake(this.command);

  final List<String> command;
  bool _on = false;
  Process? _process;

  @override
  void start() {
    if (_on) return;
    _on = true;
    unawaited(_start());
  }

  Future<void> _start() async {
    try {
      final process = await Process.start(command.first, command.sublist(1));
      unawaited(process.stdout.drain<void>());
      unawaited(process.stderr.drain<void>());
      // Stopped as it started; or stopped and started, one too many.
      if (!_on || _process != null) {
        process.kill();
        return;
      }
      _process = process;
    } on ProcessException catch (error) {
      debugPrint('Sleep not held off: $error');
    }
  }

  @override
  void stop() {
    _on = false;
    _process?.kill();
    _process = null;
  }
}
