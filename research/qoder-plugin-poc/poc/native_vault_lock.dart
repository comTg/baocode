import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'package:baocode/models/plugins/plugin_account_vault.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_account_coordination.dart';
import 'package:baocode/platform/data_dir.dart';
Future<void> main(List<String> args)async{
 if (!Platform.isWindows) throw StateError('Windows only');
 if(args.first=='child'){
   DataDirectory.current=DataDirectory(args[1]);
   await PluginAccountVault().coordination.withSiteLock(ModelPluginSite.qoder,(l)async{
    stdout.writeln('LOCKED'); await stdout.flush();await stdin.first;
   });
   return;
 }
 final dir=Directory.systemTemp.createTempSync('probe-coordination-');
 DataDirectory.current=DataDirectory(dir.path);
 final lock=PluginAccountVault().coordination;
 final child=await Process.start(Platform.resolvedExecutable,['--packages=${args[0]}',Platform.script.toFilePath(),'child',dir.path]);
 try{
  final line=await child.stdout.transform(utf8.decoder).transform(const LineSplitter()).first.timeout(const Duration(seconds:15));
  if(line!='LOCKED')throw StateError('child not ready');
  await lock.withSiteLock(ModelPluginSite.qoderCn,(l)async{});
  try{
   await lock.withSiteLock(ModelPluginSite.qoder,(l)async{});throw StateError('same site unexpectedly acquired');
  }on PluginAccountCoordinationException catch (e){if(e.failure!=PluginAccountCoordinationFailure.lockFailed) rethrow;}
  child.kill();await child.exitCode.timeout(const Duration(seconds:5));
  await lock.withSiteLock(ModelPluginSite.qoder,(l)async{});
  print('Windows Dart: lock contention refused, other site independent, exited process released lock');
 }finally{child.kill();await child.exitCode;await dir.delete(recursive:true);}
}
