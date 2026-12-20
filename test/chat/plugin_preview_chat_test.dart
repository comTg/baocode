import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/widgets/assistant_text.dart';
import 'package:baocode/kernel/claude_code/claude_code_translator.dart';
import 'package:baocode/kernel/transcript.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/models/plugins/linux_plugin_sandbox.dart';
import 'package:baocode/models/plugins/model_plugin_host.dart';
import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:baocode/models/plugins/plugin_preview.dart';
import 'package:baocode/models/plugins/plugin_preview_host.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _first = '模拟首段';
const _full = '模拟首段，模拟结束。';
const _limit = Duration(seconds: 15);

// The sandbox still verifies the pinned Node executable and only maps the
// bundled host and the three files of our synthetic plugin, not the project.
class _Launcher implements ModelPluginLauncher {
  Process? child;

  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    if (child != null) throw StateError('Unexpected second launch');
    final process = await LinuxPluginSandbox().start(
      runtime: NodeRuntimeFound(
        source: NodeRuntimeSource.custom,
        executable: spec.nodeExecutable,
        version: '24.24.0',
      ),
      hostPath: spec.hostScriptPath,
      packageDir: spec.packageDirectory,
      version: spec.packageVersion,
      site: spec.site.wireName,
    );
    child = process;
    return ModelPluginProcess.fromProcess(process);
  }
}

// Hold the tail upstream of the proxy until the first segment is visible.
// In particular a buffered, non-streaming reply cannot pass this test.
class _Gate implements PluginPreviewResponder {
  _Gate(this.host);
  final PluginPreviewHostResponder? host;
  final resume = Completer<void>();
  final calls = <PluginPreviewRequest>[];

  @override
  Stream<List<int>> respond(PluginPreviewRequest request) async* {
    calls.add(request);
    final source = host?.respond(request) ?? _synthetic(request.model);
    await for (final bytes in source) {
      yield bytes;
      if (bytes.contains(10) && !resume.isCompleted) await resume.future;
    }
  }

  Stream<List<int>> _synthetic(String model) async* {
    for (final part in [_first, _full.substring(_first.length)]) {
      final chunk = {
        'id': 'fixture-chat-1',
        'model': model,
        'choices': [
          {
            'index': 0,
            'delta': {'content': part},
            if (part != _first) 'finish_reason': 'stop',
          },
        ],
      };
      yield utf8.encode('data: ${jsonEncode(chunk)}\n\n');
    }
    yield utf8.encode('data: [DONE]\n\n');
  }
}

Future<void> _turn(
  WidgetTester tester,
  ModelPluginSite site,
  String? node,
) async {
  late Completer<void> ready;
  final transcript = Transcript();
  final visibleText = ValueNotifier('');
  addTearDown(visibleText.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: ValueListenableBuilder<String>(
          valueListenable: visibleText,
          builder: (_, value, _) => AssistantText(value),
        ),
      ),
    ),
  );
  var seq = 0;
  String text() => [
    for (var i = 0; i < transcript.length; i++)
      if (transcript.itemAt(i) case AssistantTextItem(:final raw)) raw,
  ].join();
  final translator = ClaudeTranslator(
    nextSeq: () => ++seq,
    emit: (event) {
      transcript.apply(event);
      visibleText.value = text();
      if (!ready.isCompleted && visibleText.value == _first) ready.complete();
    },
  );
  final model = site == ModelPluginSite.qoder
      ? 'fixture-chat'
      : 'fixture-cn-chat';
  final root = Directory.systemTemp.createTempSync('preview-turn-');
  final launcher = _Launcher();
  final host = node == null
      ? null
      : ModelPluginHost(
          nodeExecutable: node,
          hostScriptPath: p.absolute('assets/model_plugins/host.mjs'),
          packageDirectory: p.absolute(
            'test/models/plugins/fixtures/preview-chat-plugin',
          ),
          packageVersion: '0.0.1',
          site: site,
          launcher: launcher,
        );
  final bridge = host == null
      ? null
      : PluginPreviewHostResponder(hosts: {site: host});
  late _Gate gate;
  ModelProxy? proxy;
  AgentIsolate? engine;
  late Future<Map<String, Object?>> result;
  try {
    final started = await tester.runAsync(() async {
      ready = Completer<void>();
      gate = _Gate(bridge);
      final models = host == null
          ? [PluginPreviewModel(id: model, label: 'Fixture')]
          : [
              for (final entry in (await host.listModels() as List).cast<Map>())
                PluginPreviewModel(
                  id: entry['id'] as String,
                  label: entry['configName'] as String,
                ),
            ];
      final registry = PluginPreviewRegistry(
        responder: gate,
        catalogs: {site: PluginPreviewCatalog(synced: true, models: models)},
      );
      final providers = registry.memorySelection();
      addTearDown(providers.dispose);
      final ref = providers.proxyModelRefs.single;
      expect(ref, '@${pluginPreviewProviderId(site)}/$model');
      proxy = ModelProxy(
        provider: providers.provider,
        key: (_) async => throw StateError('No upstream key'),
        findProxy: (_) => 'DIRECT',
        pluginPreview: registry,
      );
      final endpoint = await proxy!.endpoint(pluginPreviewProviderId(site));
      expect(Uri.parse(endpoint.baseUrl).host, '127.0.0.1');
      final agent = engine = await AgentIsolate.spawn(
        EngineOptions(
          cwd: Directory(p.join(root.path, 'work')).createSyncAndPath(),
          configDir: Directory(p.join(root.path, 'config')).createSyncAndPath(),
          model: ref,
          persist: false,
          strictMcpConfig: true,
          tools: const [],
          maxTurns: 1,
          slashCommands: false,
          canAsk: false,
          systemPrompt: 'Synthetic test turn.',
          environment: {
            'HOME': root.path,
            'ANTHROPIC_BASE_URL': endpoint.baseUrl,
            'ANTHROPIC_API_KEY': endpoint.token,
          },
        ),
      );
      agent.messages.listen(translator.translate);
      // Pre-name the session so the core does not issue a separate title query.
      final renamed = agent.messages.firstWhere(
        (m) => m['type'] == 'control_response',
      );
      agent.write({
        'type': 'control_request',
        'request_id': 'title',
        'request': {'subtype': 'rename_session', 'title': 'Preview'},
      });
      expect(
        (await renamed.timeout(_limit))['response'],
        containsPair('subtype', 'success'),
      );
      result = agent.messages.firstWhere((m) => m['type'] == 'result');
      agent.write({
        'type': 'user',
        'uuid': 'test-turn',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': '你好'},
          ],
        },
        'parent_tool_use_id': null,
        'session_id': '',
      });
      return true;
    });
    if (started != true) return;
    await tester.runAsync(() async {
      // Wait in the real IO zone, outside the widget test clock.
      await Future.any([ready.future, result.then<void>((_) {})])
          .timeout(_limit);
    });
    await tester.pump();
    expect(find.text(_first, findRichText: true), findsOneWidget);
    await tester.runAsync(() async {
      gate.resume.complete();
      expect((await result.timeout(_limit))['result'], _full);
    });
    await tester.pump();
    expect(find.text(_full, findRichText: true), findsOneWidget);
    expect(find.text(_first, findRichText: true), findsNothing);
    expect(gate.calls.single.site, site);
    expect(gate.calls.single.model, model);
    expect(engine!.errors, isEmpty);
  } finally {
    await tester.runAsync(() async {
      if (engine != null) {
        if (!gate.resume.isCompleted) gate.resume.complete();
        engine!.close();
        await engine!.exited.timeout(_limit);
      }
      await proxy?.close();
      await bridge?.close();
      await launcher.child?.exitCode.timeout(_limit);
      await root.delete(recursive: true);
    });
  }
}

extension on Directory {
  String createSyncAndPath() {
    createSync();
    return path;
  }
}

void main() {
  final node = Platform.environment['BAOCODE_TEST_NODE'];
  for (final site in ModelPluginSite.values) {
    testWidgets(
      '${site.wireName}: built-in agent streams preview into chat',
      (tester) => _turn(tester, site, null),
    );
    testWidgets(
      '${site.wireName}: render from a network-isolated Node host',
      (tester) => _turn(tester, site, node),
      skip:
          !Platform.isLinux ||
          node == null ||
          !File('/usr/bin/bwrap').existsSync(),
    );
  }
}
