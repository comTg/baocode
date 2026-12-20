import 'dart:convert';
import 'dart:io';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_account_coordination.dart';

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('usage: plugin_account_lock_fixture <root> <site>');
    exitCode = 64;
    return;
  }
  try {
    final coordination = PluginAccountCoordination(rootDirectory: args[0]);
    final site = ModelPluginSite.values.firstWhere(
      (value) => value.wireName == args[1],
    );
    await coordination.withSiteLock(site, (lock) async {
      await lock.readMetadata();
      stdout.writeln('LOCKED');
      await stdout.flush();
      await stdin.transform(utf8.decoder).transform(const LineSplitter()).first;
      stdout.writeln('RELEASED');
      await stdout.flush();
    });
  } on Object catch (error) {
    stderr.writeln('fixture failed: $error');
    exitCode = 1;
  }
}
