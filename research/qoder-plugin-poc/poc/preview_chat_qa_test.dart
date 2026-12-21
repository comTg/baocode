// QA with two sibling worktrees. No external network, no user credentials.
import 'dart:async';
import 'dart:io';
import 'package:baocode/models/plugins/plugin_preview_host.dart';
import 'package:baocode/models/plugins/model_plugin_host.dart';
import 'package:baocode/models/plugins/linux_plugin_sandbox.dart';
import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:flutter_test/flutter_test.dart';
import '../../baocode-model-plugin-preview-chat/test/chat/plugin_preview_chat_harness.dart';

class SandboxLauncher implements ModelPluginLauncher {
  final List<Process> children=[];
  final List<ModelPluginSite> launches=[];
  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    final qa=Platform.environment['QA_ROOT']!;
    final sandbox=LinuxPluginSandbox.forTesting('$qa/isolation.dVYbUot2/usr/bin/bwrap');
    final child=await sandbox.start(runtime:NodeRuntimeFound(source:NodeRuntimeSource.custom,executable:spec.nodeExecutable,version:'24.24.0'),hostPath:spec.hostScriptPath,packageDir:spec.packageDirectory,version:spec.packageVersion,site:spec.site.wireName);
    children.add(child);launches.add(spec.site);
    return ModelPluginProcess.fromProcess(child);
  }
}
void main(){
 for(final site in ModelPluginSite.values){
  testWidgets('isolated plugin host -> proxy -> agent -> rendered chat (${site.wireName})', (tester) async {
    final launcher=SandboxLauncher();
    final node=Platform.environment['BAOCODE_TEST_NODE']!;
    final host=ModelPluginHost(nodeExecutable:node,hostScriptPath:File('assets/model_plugins/host.mjs').absolute.path,packageDirectory:Directory('test/models/plugins/fixtures/preview-chat-plugin').absolute.path,packageVersion:'0.0.1',site:site,launcher:launcher);
    final responder=PluginPreviewHostResponder(hosts:{site:host});
    try {
      await runPluginPreviewChat(tester,responder,site);
      expect(launcher.launches,[site]);
    } finally {
      await tester.runAsync(()async{
        await responder.close().timeout(const Duration(seconds:4));
        for(final child in launcher.children){await child.exitCode.timeout(const Duration(seconds:4));}
      });
    }
  },timeout:const Timeout(Duration(seconds:55)));
 }
}
