// Independent QA: checked releases, no browser, no network, no real tokens.
import 'dart:io';
import 'dart:async';
import 'package:crypto/crypto.dart';
import 'package:baocode/models/plugins/linux_plugin_sandbox.dart';
import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_offline_channel.dart';
import 'package:baocode/models/plugins/plugin_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

class Fake implements PluginOfflineResponder {
 final polls=<int>[];
 int exchanges=0,identities=0,catalogs=0;
 final began=Completer<void>();
 final expiry=DateTime.now().add(const Duration(hours:1)).millisecondsSinceEpoch;
 @override
 PluginOfflinePollStatus poll({required site,required operationId,required generation,required pollIndex}) {
   polls.add(pollIndex);if(!began.isCompleted)began.complete();
   return pollIndex==1 ? PluginOfflinePollStatus.pending:PluginOfflinePollStatus.approved;
 }
 @override
 PluginOfflineSyntheticSession exchange({required site,required operationId,required generation}) {
   exchanges++;
   return PluginOfflineSyntheticSession(uid:'fixture-qa-257',expiresAtMillis:expiry,syntheticToken:'synthetic-fixture-qa-session');
 }
 @override
 PluginOfflineIdentity identity({required site,required operationId,required generation}) {
   identities++;
   return const PluginOfflineIdentity(uid:'fixture-qa-257',label:'模拟授权');
 }
 @override
 PluginOfflineCatalog catalog({required site,required operationId,required generation}) {
   catalogs++;
   return const PluginOfflineCatalog(models:[PluginOfflineCatalogModel(id:'mock-only',name:'模拟目录')]);
 }
}
void main(){
 final qa=Platform.environment['QA_ROOT']!;
 final host=File('test/models/plugins/fixtures/offline-adapter.mjs').absolute.path;
 final runner=LinuxPluginSandbox.forTesting('$qa/isolation.dVYbUot2/usr/bin/bwrap');
 final runtime=NodeRuntimeFound(source:NodeRuntimeSource.custom,executable:'$qa/host-smoke.Y5qQCIjm/node',version:'24.24.0');
 for(final v in ['0.2.108','0.2.109']){
  final dir='$qa/pkg-lifecycle-VRBVSD/model-plugins/packages/qoder/$v';
  final release=PluginPackageCatalog.builtIn.release(v)!;
  for(final site in ModelPluginSite.values){
   for(final op in ['authorize','pat','cancel','catalog']){
    test('$v ${site.wireName}: $op in offline sandbox',() async {
      for(final file in pluginPackageFileNames){
        final digest=await sha256.bind(File('$dir/$file').openRead()).first;
        expect(digest.toString(),release.sha256For(file));
      }
      final process=await runner.start(runtime:runtime,hostPath:host,packageDir:dir,version:v,site:site.wireName);
      final responder=Fake();
      final channel=PluginOfflineChannel(process:ModelPluginProcess.fromProcess(process),site:site,package:PluginOfflinePackage(name:modelPluginPackageName,version:v,digest:release.indexMjsSha256),purpose:op=='catalog'?PluginOfflinePurpose.simulatedCatalog:op=='pat'?PluginOfflinePurpose.simulatedPat:PluginOfflinePurpose.simulatedAuth,responder:responder,pollInterval:const Duration(milliseconds:20),timeout:const Duration(seconds:8));
      try {
        final result=channel.run();
        if(op=='authorize'){
          final session=await result as PluginOfflineAuthResult;
          expect(session.uid,'fixture-qa-257'); expect(session.expiresAtMillis,responder.expiry);
          expect(responder.polls,[1,2]); expect(responder.exchanges,1); expect(responder.identities,1);
        }else if(op=='pat'){
          final session=await result as PluginOfflineAuthResult;
          expect(session.uid,'fixture-qa-257');expect(session.expiresAtMillis,responder.expiry);
          expect(session.identity?.uid,session.uid);expect(session.syntheticToken,'synthetic-fixture-qa-session');
          expect(responder.polls,isEmpty);expect(responder.exchanges,1);expect(responder.identities,1);
        }else if(op=='cancel'){
          final check=expectLater(result,throwsA(isA<PluginOfflineException>().having((e)=>e.failure,'reason',PluginOfflineFailure.cancelled)));
          await responder.began.future.timeout(const Duration(seconds:3)); channel.cancel(); await check;
          expect(responder.exchanges,0);
        }else{
          await expectLater(result,throwsA(isA<PluginOfflineException>().having((e)=>e.code,'fallback','catalog_unavailable')));
          expect(responder.exchanges,0);
        }
      } finally {
        channel.cancel();await process.exitCode.timeout(const Duration(seconds:3));
      }
    });
   }
  }
 }
}
