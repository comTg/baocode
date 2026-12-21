// One-off acceptance test. Disposable app data dir, default downloader, actual isolated plugin checks.
import 'dart:io';
import 'package:baocode/models/plugins/plugin_settings.dart';
import 'package:baocode/models/plugins/plugin_settings_io.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:flutter_test/flutter_test.dart';

void main(){
  TestWidgetsFlutterBinding.ensureInitialized();
  // This dedicated acceptance process, unlike widget unit tests, requires the real npm registry.
  HttpOverrides.global = null;
  test('Settings service: real bundled host, trusted runtime and offline preflight',() async {
    final data=await Directory(Platform.environment['QA_ROOT']!).createTemp('settings-flow-');
    print('qa ${data.path}');
    DataDirectory.current=DataDirectory(data.path);
    final service=createModelPluginSettingsService();
    expect(service.isolationSupported,isTrue);
    expect(await service.isolatorAvailable(),isTrue);
    final status=await service.status();
    expect(status.current,isNull);
    const roots=<String>[];
    final node=NodeRuntimeSettings(mode:NodeMode.custom,path:Platform.environment['BAOCODE_TEST_NODE']!);
    final result=await service.checkNode(node:node,projectDirectories:roots);
    expect(result.available,isTrue);
    expect(result.version,'24.24.0');
    expect(data.listSync(),isEmpty);
    final state=await service.install(status.latestApproved,node:node,projectDirectories:roots,allowManagedNodeDownload:false);
    expect(state.current,'0.2.109');
    final locked=await service.setLock(state.current);
    expect(locked.locked,state.current);
    final verified=await service.checkInstalled(node:node,projectDirectories:roots,allowManagedNodeDownload:false);
    expect(verified.current,state.current);
    expect((await service.setLock(null)).locked,isNull);
    expect(Directory('${data.path}/model-plugins/node').existsSync(),isFalse);
    print('Node ${result.version}, plugin ${state.current}; verified, locked, checked and unlocked.');
  },timeout:const Timeout(Duration(minutes:2)));
}
