// External QA. Uses the offline test fixture, mock key service and temporary coordination root only.
import 'dart:async';
import 'dart:io';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_catalog.dart';
import 'package:baocode/models/plugins/plugin_offline_channel.dart';
import 'package:baocode/models/plugins/plugin_credential_store.dart';
import 'package:flutter_test/flutter_test.dart';

class MockFlow implements PluginAccountLoginAdapter, PluginAccountRefreshAdapter, PluginOfflineResponder {
  String uid = 'fixture-account';
  int refreshes = 0;
  final int expiry = DateTime.now().add(const Duration(hours:2)).millisecondsSinceEpoch;
  @override
  PluginOfflinePollStatus poll({required site,required operationId,required generation,required pollIndex})=>pollIndex==1 ? PluginOfflinePollStatus.pending : PluginOfflinePollStatus.approved;
  @override
  PluginOfflineSyntheticSession exchange({required site,required operationId,required generation})=>PluginOfflineSyntheticSession(uid:uid,expiresAtMillis:expiry,syntheticToken:'synthetic-fixture-session');
  @override
  PluginOfflineIdentity identity({required site,required operationId,required generation})=>PluginOfflineIdentity(uid:uid,label:'fixture');
  @override
  PluginOfflineCatalog catalog({required site,required operationId,required generation})=>const PluginOfflineCatalog(models:[PluginOfflineCatalogModel(id:'fixture-model',name:'模拟目录')]);
  Future<PluginOfflineResult> run(ModelPluginSite site,PluginOfflinePurpose purpose) async {
    final release=PluginPackageCatalog.builtIn.release('0.2.109')!;
    final script=File('test/models/plugins/fixtures/offline-host.mjs').absolute.path;
    final proc=await Process.start(Platform.environment['BAOCODE_TEST_NODE']!,['--permission','--allow-fs-read=$script',script],workingDirectory:'/',environment:const {},includeParentEnvironment:false);
    final ch=PluginOfflineChannel(process:ModelPluginProcess.fromProcess(proc),site:site,package:PluginOfflinePackage(name:modelPluginPackageName,version:release.version,digest:release.indexMjsSha256),purpose:purpose,responder:this,pollInterval:const Duration(milliseconds:10));
    try{return await ch.run();} finally{await proc.exitCode.timeout(const Duration(seconds:3));}
  }
  PluginLoginCredential build(ModelPluginSite site,String id,String token)=>PluginLoginCredential(site:site,uid:id,machineId:'fixture-machine',expiresAtMillis:expiry,deviceToken:'fixture-device',deviceRefresh:'fixture-d-refresh',chatToken:token,chatRefresh:'fixture-refresh-$refreshes',deviceChat:false);
  @override
  Future<PluginLoginCredential> authorize({required site,required cancellation}) async {
    final result=await run(site,PluginOfflinePurpose.simulatedAuth) as PluginOfflineAuthResult;
    return build(result.site,result.uid,result.syntheticToken);
  }
  @override
  Future<PluginLoginCredential> refresh(PluginAccountRefreshRequest request) async {
    refreshes++;
    return build(request.site,request.uid,'fixture-refresh-$refreshes');
  }
}
void main(){
  for(final site in ModelPluginSite.values){
    test('${site.wireName}: simulated Node authorization, restart, rotation, catalog, stale disconnect',()async{
      expect(File('/usr/bin/secret-tool').readAsStringSync().contains('Local QA command stand-in'),isTrue);
      final root=Directory.systemTemp.createTempSync('qa-account-flow-');
      final flow=MockFlow();
      final store=createPluginCredentialStore();
      PluginAccountManager manager()=>PluginAccountManager(secretStore:store,loginAdapter:flow,refreshAdapter:flow,coordination:PluginAccountCoordination(rootDirectory:root.path));
      final a=manager(),b=manager();
      addTearDown(()async{await a.close();await b.close();await store.delete(site.wireName);root.deleteSync(recursive:true);});
      expect((await a.login(site)).status,PluginAccountStatus.connected);
      expect((await b.restore(site)).status,PluginAccountStatus.connected);
      final replies=await Future.wait([a.refresh(site),b.refresh(site)]);
      expect(replies.every((s)=>s.status==PluginAccountStatus.connected),isTrue);
      expect(flow.refreshes,1);
      final result=await flow.run(site,PluginOfflinePurpose.simulatedCatalog) as PluginOfflineCatalogResult;
      expect(result.models.single.name,'模拟目录');
      expect((await b.disconnect(site)).status,PluginAccountStatus.disconnected);
      flow.uid='fixture-new-account';
      expect((await b.login(site)).status,PluginAccountStatus.connected);
      final current=await store.read(site.wireName);
      expect(current,isNotNull);
      await a.refresh(site); await a.refresh(site); await a.disconnect(site);
      expect(flow.refreshes,1);
      expect(await store.read(site.wireName)==current,isTrue);
      await a.restore(site);
      expect((await a.disconnect(site)).status,PluginAccountStatus.disconnected);
      expect(await store.read(site.wireName),isNull);
    });
  }
}
