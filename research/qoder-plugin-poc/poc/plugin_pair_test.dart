// Acceptance test across two independent feature checkouts. Run from the Linux isolation checkout.
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:baocode/models/plugins/linux_plugin_sandbox.dart';
import 'package:baocode/models/plugins/node_release.dart';
import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:baocode/models/proxy/translate/openai_chat_response.dart';

import '../../baocode-model-plugin-host/lib/models/plugins/model_plugin_host.dart';

const hostRoot = '/mnt/d/code/mygit/baocode-model-plugin-host';
final qa = Platform.environment['NODE_QA']!;
final binary = Platform.environment['BAOCODE_TEST_NODE']!;
final bwrap = Platform.environment['BAOCODE_TEST_BWRAP']!;

class Offline implements ModelPluginLauncher {
  final NodeRuntimeFound runtime;
  Offline(this.runtime);
  int launches = 0;
  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    expect(spec.nodeExecutable, runtime.executable);
    launches++;
    final proc = await LinuxPluginSandbox.forTesting(bwrap).start(
      runtime: runtime,
      hostPath: spec.hostScriptPath,
      packageDir: spec.packageDirectory,
      version: spec.packageVersion,
      site: spec.site.wireName,
    );
    return ModelPluginProcess.fromProcess(proc);
  }
}

void main() {
  late NodeRuntimeFound rt;
  setUpAll(() async {
    final result = await NodeRuntimeResolver(
      settings: {
        'modelPlugins.nodeMode': 'custom',
        'modelPlugins.nodePath': binary,
      },
      approvedSha256: {NodeRelease.executableSha256For(Abi.current())!},
    ).resolve();
    if (result is NodeRuntimeUnavailable) fail(result.reason);
    rt = result as NodeRuntimeFound;
  });
  for (final (version, dir) in [
    ('0.2.108', 'pkg-0.2.108-gnzbrw7y'),
    ('0.2.109', 'pkg-0.2.109-a_y9ahz4'),
  ]) {
    for (final site in ModelPluginSite.values) {
      test(
        'bwrap / official Node / public npm $version / ${site.wireName}, offline',
        () async {
          final launcher = Offline(rt);
          final host = ModelPluginHost(
            nodeExecutable: rt.executable,
            hostScriptPath: '$hostRoot/assets/model_plugins/host.mjs',
            packageDirectory: '$qa/$dir',
            packageVersion: version,
            site: site,
            launcher: launcher,
            handshakeTimeout: const Duration(seconds: 15),
          );
          addTearDown(host.close);
          expect(launcher.launches, 0);
          final models = await host.listModels() as Map;
          expect(models, isNotEmpty);
          print('offline catalog ${models.length}');
          await expectLater(
            host.chat({
              'model': models.keys.first,
              'stream': true,
              'messages': [
                {'role': 'user', 'content': 'offline fixture'},
              ],
            }).drain<void>(),
            throwsA(
              isA<ModelPluginException>().having(
                (e) => e.code,
                'code',
                'not_logged_in',
              ),
            ),
          );
          expect(launcher.launches, 1);
          await host.close();
          expect(host.isRunning, false);
        },
      );
    }
  }
  test('isolated fixture -> host -> actual BaoCode stream translator; cancel, reuse', () async {
    final dir = await Directory(qa).createTemp('selftest-');
    final src = '$hostRoot/test/models/plugins/fixtures/qoder-plugin';
    for (final name in ['package.json', 'opencode.mjs']) {
      await File('$src/$name').copy('${dir.path}/$name');
    }
    await File('${dir.path}/index.mjs').writeAsString('export {};\n');
    final launcher = Offline(rt);
    final host = ModelPluginHost(
      nodeExecutable: rt.executable,
      hostScriptPath: '$hostRoot/assets/model_plugins/host.mjs',
      packageDirectory: dir.path,
      packageVersion: '0.2.109',
      site: ModelPluginSite.qoder,
      launcher: launcher,
      handshakeTimeout: const Duration(seconds: 15),
    );
    addTearDown(host.close);
    Stream<List<int>> chat(String input) => host.chat({
      'model': 'fixture',
      'stream': true,
      'messages': [
        {'role': 'user', 'content': input},
      ],
    });
    expect(utf8.decode(await chat('__slow__').first), contains('first'));
    final translator = OpenAIChatResponseTranslator({
      'model': 'fixture',
      'stream': true,
    });
    final events = await chat('synthetic')
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .expand(translator.convert)
        .join();
    for (final value in [
      '你好',
      '世界',
      'tool_use',
      'call_fixture',
      'read_file',
      'notes.txt',
      'message_stop',
    ]) {
      expect(events, contains(value));
    }
    expect(launcher.launches, 1);
    await host.close();
    expect(host.isRunning, false);
  });
}
