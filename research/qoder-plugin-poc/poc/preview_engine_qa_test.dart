// External isolated validation. In-memory catalog derived only from the self-written test fixture.
import 'dart:io';
import 'package:bao_agent/bao_agent.dart';
import 'package:baocode/models/plugins/plugin_preview_host.dart';
import 'package:baocode/models/plugins/plugin_preview.dart';
import 'package:baocode/models/plugins/model_plugin_host.dart';
import 'package:baocode/models/plugins/linux_plugin_sandbox.dart';
import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

class Launcher implements ModelPluginLauncher {
 final children=<Process>[];
 @override
 Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec)async{
  final sandbox=LinuxPluginSandbox.forTesting('${Platform.environment['QA_ROOT']}/isolation.dVYbUot2/usr/bin/bwrap');
  final proc=await sandbox.start(runtime:NodeRuntimeFound(source:NodeRuntimeSource.custom,version:'24.24.0',executable:spec.nodeExecutable),hostPath:spec.hostScriptPath,packageDir:spec.packageDirectory,version:spec.packageVersion,site:spec.site.wireName);
  children.add(proc);return ModelPluginProcess.fromProcess(proc);
 }
}
void main(){
 for(final site in ModelPluginSite.values){
  test('${site.name} isolated list -> model ref -> AgentIsolate -> proxy -> same sandbox',()async{
    final root=Directory.systemTemp.createTempSync('engine-site-qa-');
    final project=Directory('${root.path}/project')..createSync();
    final config=Directory('${root.path}/config')..createSync();
    addTearDown(()async{await root.delete(recursive:true);});
    final launcher=Launcher();
    final host=ModelPluginHost(nodeExecutable:Platform.environment['BAOCODE_TEST_NODE']!,hostScriptPath:File('assets/model_plugins/host.mjs').absolute.path,packageDirectory:Directory('test/models/plugins/fixtures/preview-chat-plugin').absolute.path,packageVersion:'0.0.1',site:site,launcher:launcher);
    final responder=PluginPreviewHostResponder(hosts:{site:host});
    addTearDown(()async{await responder.close();for(final p in launcher.children){await p.exitCode.timeout(const Duration(seconds:4));}});
    final listed=await host.listModels();
    final ids=listed is Map?listed.keys.cast<String>().toList():(listed as List).map((m)=>m is Map?m['id'] as String:m as String).toList();
    expect(ids,[site==ModelPluginSite.qoder?'fixture-chat':'fixture-cn-chat']);
    final preview=PluginPreviewRegistry(responder:responder,catalogs:{site:PluginPreviewCatalog(synced:true,models:[PluginPreviewModel(id:ids.single,label:'模拟')])});
    final providers=preview.memorySelection(); addTearDown(providers.dispose);
    final proxy=ModelProxy(provider:providers.provider,key:(_)=>throw StateError('unexpected upstream'),findProxy:(_)=>'DIRECT',pluginPreview:preview);
    addTearDown(proxy.close);
    final endpoint=await proxy.endpoint(pluginPreviewProviderId(site));
    final ref=providers.proxyModelRefs.single;
    final agent=await AgentIsolate.spawn(EngineOptions(cwd:project.path,configDir:config.path,persist:false,model:ref,tools:const [],maxTurns:1,strictMcpConfig:true,slashCommands:false,canAsk:false,systemPrompt:'Only return synthetic fixture text.',environment:{'HOME':root.path,'PATH':'/usr/bin:/bin','ANTHROPIC_BASE_URL':endpoint.baseUrl,'ANTHROPIC_API_KEY':endpoint.token}));
    addTearDown(()async{agent.close();await agent.exited.timeout(const Duration(seconds:10));});
    final result=agent.messages.firstWhere((msg)=>msg['type']=='result');
    agent.write({'type':'user','uuid':'user-qa','message':{'role':'user','content':[{'type':'text','text':'模拟普通问候'}]},'parent_tool_use_id':null,'session_id':''});
    final ended=await result.timeout(const Duration(seconds:25));
    expect(ended['result'],'模拟首段，模拟结束。');expect(launcher.children,hasLength(1));
    expect(agent.errors,isEmpty);expect(project.listSync(),isEmpty);
  });
 }
}
