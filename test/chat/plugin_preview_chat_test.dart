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
import 'package:baocode/models/plugins/plugin_packages.dart';
import 'package:baocode/models/proxy/model_proxy.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _first = '模拟首段';
const _full = '模拟首段，模拟结束。';
const _limit = Duration(seconds: 15);
const _firstTurnVersions = ['0.2.108', '0.2.109'];
const _hostPlaceholder = '__BUNDLED_HOST__';
final _firstBytes = utf8.encode(_first);
final _tailBytes = utf8.encode(_full.substring(_first.length));

bool _containsBytes(List<int> bytes, List<int> needle) {
  for (var i = 0; i + needle.length <= bytes.length; i++) {
    var matches = true;
    for (var j = 0; j < needle.length; j++) {
      if (bytes[i + j] != needle[j]) {
        matches = false;
        break;
      }
    }
    if (matches) return true;
  }
  return false;
}

int _countOccurrences(String text, String needle) {
  var count = 0;
  var index = 0;
  while (true) {
    index = text.indexOf(needle, index);
    if (index < 0) return count;
    count++;
    index += needle.length;
  }
}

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
    final seen = <int>[];
    var held = false;
    await for (final bytes in source) {
      if (!held) {
        seen.addAll(bytes);
        if (_containsBytes(seen, _tailBytes)) {
          throw StateError('The tail arrived before the first segment paused.');
        }
        if (_containsBytes(seen, _firstBytes)) {
          held = true;
          yield bytes;
          if (!resume.isCompleted) await resume.future;
          continue;
        }
      }
      yield bytes;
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
  String? node, {
  String? hostScriptPath,
  String? packageDirectory,
  String? packageVersion,
  bool assertHostCatalog = false,
}) async {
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
  late String model;
  final root = Directory.systemTemp.createTempSync('preview-turn-');
  final launcher = _Launcher();
  final host = node == null
      ? null
      : ModelPluginHost(
          nodeExecutable: node,
          hostScriptPath:
              hostScriptPath ?? p.absolute('assets/model_plugins/host.mjs'),
          packageDirectory:
              packageDirectory ??
              p.absolute('test/models/plugins/fixtures/preview-chat-plugin'),
          packageVersion: packageVersion ?? '0.0.1',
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
      late final List<PluginPreviewModel> models;
      if (host == null) {
        model = site == ModelPluginSite.qoder
            ? 'fixture-chat'
            : 'fixture-cn-chat';
        models = [PluginPreviewModel(id: model, label: 'Fixture')];
      } else {
        final entries = (await host.listModels() as List).cast<Map>();
        if (assertHostCatalog) {
          expect(entries, hasLength(1));
          final entry = entries.single;
          expect(entry['id'], isA<String>());
          expect(entry['name'], isA<String>());
        }
        models = [
          for (final entry in entries)
            PluginPreviewModel(
              id: entry['id'] as String,
              label: (entry['name'] ?? entry['configName']) as String,
            ),
        ];
        model = models.single.id;
      }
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
            ...pluginPreviewAgentEnvironment,
          },
        ),
      );
      agent.messages.listen(translator.translate);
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
      // Stop the untitled session before counting calls, including any
      // automatic title query that might have reached the responder.
      engine!.close();
      await engine!.exited.timeout(_limit);
      expect(gate.calls, hasLength(1));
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

String? _firstTurnSkip(String? node, String? packagesRoot) {
  if (!Platform.isLinux) return 'Requires Linux with bubblewrap.';
  if (node == null || node.isEmpty) {
    return 'Set BAOCODE_TEST_NODE to a verified Node executable.';
  }
  if (!File('/usr/bin/bwrap').existsSync()) {
    return 'Requires bubblewrap at /usr/bin/bwrap.';
  }
  if (packagesRoot == null || packagesRoot.isEmpty) {
    return 'Set BAOCODE_TEST_QODER_PACKAGES to the approved package root.';
  }
  return null;
}

void _verifyApprovedPackage(String packagesRoot, String version) {
  final release = PluginPackageCatalog.builtIn.release(version);
  if (release == null) {
    fail('Approved package release $version is missing from the catalog.');
  }
  final packageDirectory = p.join(p.absolute(packagesRoot), version);
  final directoryType = FileSystemEntity.typeSync(
    packageDirectory,
    followLinks: false,
  );
  if (directoryType != FileSystemEntityType.directory) {
    fail('Approved package directory is missing: $packageDirectory');
  }
  for (final name in pluginPackageFileNames) {
    final filePath = p.join(packageDirectory, name);
    final fileType = FileSystemEntity.typeSync(filePath, followLinks: false);
    if (fileType != FileSystemEntityType.file) {
      fail('Approved package file is missing: $version/$name');
    }
    final file = File(filePath);
    if (file.lengthSync() > maxPluginPackageFileBytes) {
      fail('Approved package file is too large: $version/$name');
    }
    final digest = sha256.convert(file.readAsBytesSync()).toString();
    final expected = release.sha256For(name);
    if (expected == null || digest != expected) {
      fail('Approved package file digest mismatch: $version/$name');
    }
  }
}

File _writeFirstTurnHost() {
  final hostBytes = File(p.absolute('assets/model_plugins/host.mjs'))
      .readAsBytesSync();
  final template = File(
    p.absolute('test/models/plugins/fixtures/first-turn.mjs'),
  ).readAsStringSync();
  if (_countOccurrences(template, _hostPlaceholder) != 1) {
    fail('The first-turn fixture must contain one $_hostPlaceholder.');
  }
  final hostUrl = 'data:text/javascript;base64,${base64Encode(hostBytes)}';
  final directory = Directory.systemTemp.createTempSync('first-turn-host-');
  final file = File(p.join(directory.path, 'host.mjs'));
  file.writeAsStringSync(template.replaceFirst(_hostPlaceholder, hostUrl));
  return file;
}

void main() {
  final node = Platform.environment['BAOCODE_TEST_NODE'];
  final packagesRoot = Platform.environment['BAOCODE_TEST_QODER_PACKAGES'];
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
  for (final version in _firstTurnVersions) {
    for (final site in ModelPluginSite.values) {
      testWidgets(
        '${site.wireName} $version: approved plugin PAT signs in, syncs and '
        'streams the first turn',
        (tester) async {
          final root = packagesRoot;
          if (root == null || root.isEmpty) {
            fail('BAOCODE_TEST_QODER_PACKAGES is required.');
          }
          _verifyApprovedPackage(root, version);
          final hostFile = _writeFirstTurnHost();
          addTearDown(() async {
            final directory = hostFile.parent;
            if (!directory.existsSync()) return;
            try {
              await directory.delete(recursive: true);
            } on FileSystemException {
              // Best effort cleanup.
            }
          });
          await _turn(
            tester,
            site,
            node,
            hostScriptPath: hostFile.path,
            packageDirectory: p.join(p.absolute(root), version),
            packageVersion: version,
            assertHostCatalog: true,
          );
        },
        skip: _firstTurnSkip(node, packagesRoot) != null,
      );
    }
  }
}
