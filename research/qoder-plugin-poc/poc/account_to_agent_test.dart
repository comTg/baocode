// One-off QA: simulated authorization via the reviewed package, then separate
// self-written fixtures for the catalog and chat. Only loopback is available.
import 'dart:io';
import 'package:bao_agent/bao_agent.dart';
import 'package:baocode/models/plugins/plugin_preview_session.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/plugins/plugin_catalog.dart';
import 'package:baocode/models/plugins/plugin_offline_channel.dart';
import 'package:baocode/models/plugins/plugin_preview_host.dart';
import 'package:baocode/models/plugins/plugin_preview.dart';
import 'package:baocode/models/plugins/model_plugin_host.dart';
import 'package:baocode/models/plugins/linux_plugin_sandbox.dart';
import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

final qa=Platform.environment['QA_ROOT']!;
final node=Platform.environment['BAOCODE_TEST_NODE']!;
final runtime=NodeRuntimeFound(source:NodeRuntimeSource.custom,executable:node,version:'24.24.0');
final sandbox=LinuxPluginSandbox.forTesting('$qa/isolation.dVYbUot2/usr/bin/bwrap');
String model(ModelPluginSite s)=>s==ModelPluginSite.qoder?'fixture-chat':'fixture-cn-chat';
String fixture(String path)=>File('test/models/plugins/fixtures/$path').absolute.path;
class Services implements ModelPluginLauncher,PluginOfflineResponder {
 final children=<Process>[];
 int chats=0;
 bool unavailable=true;
 @override
 Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec)async{
   chats++;
   final proc=await sandbox.start(runtime:runtime,hostPath:spec.hostScriptPath,packageDir:spec.packageDirectory,version:spec.packageVersion,site:spec.site.wireName);
   children.add(proc);return ModelPluginProcess.fromProcess(proc);
 }
 @override
 PluginOfflinePollStatus poll({required site,required operationId,required generation,required pollIndex})=>PluginOfflinePollStatus.approved;
 @override
 PluginOfflineSyntheticSession exchange({required site,required operationId,required generation})=>PluginOfflineSyntheticSession(uid:'fixture-user',expiresAtMillis:DateTime.now().add(const Duration(hours:1)).millisecondsSinceEpoch,syntheticToken:'synthetic-fixture-session');
 @override
 PluginOfflineIdentity identity({required site,required operationId,required generation})=>const PluginOfflineIdentity(uid:'fixture-user',label:'模拟授权');
 @override
 PluginOfflineCatalog catalog({required site,required operationId,required generation})=>PluginOfflineCatalog(models:[PluginOfflineCatalogModel(id:model(site),name:'模拟目录')]);
 Future<PluginPreviewChannel> create(ModelPluginSite site, PluginOfflinePurpose purpose)async{
   const v='0.2.109';
   final dir='$qa/pkg-lifecycle-VRBVSD/model-plugins/packages/qoder/$v';
   final rel=PluginPackageCatalog.builtIn.release(v)!;
   for(final f in pluginPackageFileNames){expect((await sha256.bind(File('$dir/$f').openRead()).first).toString(),rel.sha256For(f));}
   final real=purpose==PluginOfflinePurpose.simulatedAuth||unavailable;
   final proc=await sandbox.start(runtime:runtime,hostPath:fixture(real?'offline-adapter.mjs':'offline-host.mjs'),packageDir:dir,version:v,site:site.wireName);children.add(proc);
   return PluginPreviewOfflineChannel(PluginOfflineChannel(process:ModelPluginProcess.fromProcess(proc),site:site,package:PluginOfflinePackage(name:modelPluginPackageName,version:v,digest:rel.indexMjsSha256),purpose:purpose,responder:this,timeout:const Duration(seconds:8)));
 }
}
void main(){
 for(final method in PluginPreviewLoginMethod.values) for(final site in ModelPluginSite.values){
  test('${method.name} ${site.name} isolated authorization, withheld fallback, synthetic sync, agent, logout',()async{
    final root=Directory.systemTemp.createTempSync('preview-site-qa-');
    final project=Directory('${root.path}/project')..createSync();
    final config=Directory('${root.path}/config')..createSync();
    addTearDown(()async{await root.delete(recursive:true);});
    final services=Services();
    final host=ModelPluginHost(nodeExecutable:node,hostScriptPath:File('assets/model_plugins/host.mjs').absolute.path,packageDirectory:fixture('preview-chat-plugin'),packageVersion:'0.0.1',site:site,launcher:services);
    final bridge=PluginPreviewHostResponder(hosts:{site:host});
    final session=PluginPreviewSession(responder:bridge,channelFactory:services.create);
    addTearDown(()async{await session.close();await bridge.close();for(final p in services.children){await p.exitCode.timeout(const Duration(seconds:4));}});
    void empty(){final choices=session.memorySelection();expect(choices.proxyModelRefs,isEmpty);choices.dispose();}
    empty();expect((await session.login(site,method:method)).status,PluginAccountStatus.connected);empty();
    expect(await session.syncCatalog(site),isFalse);empty();expect(services.chats,0);
    services.unavailable=false;expect(await session.syncCatalog(site),isTrue);
    expect(session.snapshot(site).modelsSynced,isTrue);
    final providers=session.memorySelection();addTearDown(providers.dispose);
    final proxy=ModelProxy(provider:providers.provider,key:(_)=>throw StateError('unexpected upstream'),findProxy:(_)=>'DIRECT',pluginPreview:session.registry);
    addTearDown(proxy.close);
    final endpoint=await proxy.endpoint(pluginPreviewProviderId(site));
    final ref=providers.proxyModelRefs.single;
    expect(ref,'@${pluginPreviewProviderId(site)}/${model(site)}');
    final agent=await AgentIsolate.spawn(EngineOptions(cwd:project.path,configDir:config.path,persist:false,model:ref,tools:const [],maxTurns:1,strictMcpConfig:true,slashCommands:false,canAsk:false,systemPrompt:'Only return synthetic text.',environment:{'HOME':root.path,'ANTHROPIC_BASE_URL':endpoint.baseUrl,'ANTHROPIC_API_KEY':endpoint.token}));
    addTearDown(()async{agent.close();await agent.exited.timeout(const Duration(seconds:10));});
    final named=agent.messages.firstWhere((m)=>m['type']=='control_response');
    agent.write({'type':'control_request','request_id':'title','request':{'subtype':'rename_session','title':'Fixture'}});await named.timeout(const Duration(seconds:5));
    final result=agent.messages.firstWhere((msg)=>msg['type']=='result');
    agent.write({'type':'user','uuid':'user-qa','message':{'role':'user','content':[{'type':'text','text':'模拟问候'}]},'parent_tool_use_id':null,'session_id':''});
    expect((await result.timeout(const Duration(seconds:15)))['result'],'模拟首段，模拟结束。');
    expect(services.chats,1);expect(agent.errors,isEmpty);expect(project.listSync(),isEmpty);
    await session.disconnect(site);empty();expect(session.registry.bindingFor(providers.providers.single),isNull);
  },timeout:const Timeout(Duration(seconds:50)));
 }
}
