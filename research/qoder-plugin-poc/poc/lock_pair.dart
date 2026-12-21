import 'dart:io';
import 'package:baocode/models/plugins/plugin_account_coordination.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart';
Future<void> main(List<String> args) async {
  final locks = PluginAccountCoordination(rootDirectory:args[0]);
  final site = ModelPluginSite.values.byName(args[1]);
  print('ready');
  await locks.withSiteLock(site, (lock) async {
    print('locked');
    if (args[2] == 'hold') {
      await stdin.first;
    }
  });
  print('done');
}
