import 'dart:async';

import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/kernel/plugins/kernel_plugin_manager.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';

import '../kernel_test.dart' show FakeCli;
import 'fake_antigravity_plugin_manager.dart';

/// Without the Qoder plugin, till [installLegacyPlugin] is let through.
class _Manager extends FakeAntigravityPluginManager {
  _Manager() : super(installed: []);

  int asked = 0;
  Completer<void> network = Completer();

  @override
  List<CatalogEntry> get catalog => const [
    CatalogEntry(
      id: 'qoder',
      name: '@baocode/kernel-qoder',
      label: 'Qoder',
      description: 'Qoder',
      source: 'bundled:qoder',
      bundled: true,
    ),
  ];

  @override
  Future<void> installLegacyPlugin(String id) async {
    asked++;
    await network.future;
    arrive();
  }

  void arrive() {
    installed.add(
      InstalledPluginRecord(
        id: 'qoder',
        name: '@baocode/kernel-qoder',
        version: '0.1.0',
        source: 'bundled:qoder',
        enabled: true,
        installedAt: DateTime.utc(2026),
        manifest: const KernelPluginManifest(
          id: 'qoder',
          name: '@baocode/kernel-qoder',
          version: '0.1.0',
          label: 'Qoder',
          description: 'Qoder',
          entry: './src/index.ts',
          apiVersion: 2,
          protocolMode: KernelPluginManifest.claudeStreamProtocolMode,
          supportsRemote: true,
          capabilities: {KernelCapability.model},
          platforms: [],
          configSchema: [],
          hasRuntimeDependencies: false,
        ),
      ),
    );
    notifyListeners();
  }
}

void main() {
  late _Manager manager;
  late Map<String, Object?> settings;
  late ModelProviders providers;
  late List<ClaudeLaunch> launches;
  late ClaudeCodeKernel kernel;

  setUp(() {
    final previous = KernelPluginManager.current;
    KernelPluginManager.current = manager = _Manager();
    settings = {
      ModelProviders.providersKey: [
        {
          'id': 'provider-2',
          'name': 'Qoder',
          'protocol': 'qoder-acp',
          'models': [
            {'id': 'flash'},
          ],
        },
        {
          'id': 'other',
          'name': 'Other',
          'protocol': 'anthropic',
          'baseUrl': 'https://example.com',
          'models': [
            {'id': 'one'},
          ],
        },
      ],
    };
    providers = ModelProviders(
      read: (key) => settings[key],
      write: (key, value) async => settings[key] = value,
      secrets: MemorySecretStore(),
    );
    launches = [];
    kernel = ClaudeCodeKernel(
      MockKernels.claudeCode,
      const KernelContext(
        cwd: '/home/me/app',
        settings: {'model': '@provider-2/flash'},
      ),
      providers: providers,
      start: (launch) async {
        launches.add(launch);
        return FakeCli();
      },
    );
    addTearDown(() {
      kernel.dispose();
      providers.dispose();
      KernelPluginManager.current = previous;
      manager.dispose();
    });
  });

  test('a conversation of a retired upstream waits for its plugin, then '
      'starts on its own model', () async {
    expect(kernel.model.selected, '@plugin:qoder/flash');
    expect(
      kernel.model.options.map((option) => option.id),
      contains('@plugin:qoder/flash'),
    );

    kernel.send(const KernelTurn(id: 'u1', text: 'hello'));
    await pumpEventQueue();
    expect(manager.asked, 1);
    expect(launches, isEmpty);
    expect(kernel.health.status, KernelHealthStatus.starting);

    manager.network.complete();
    await pumpEventQueue();
    expect(launches.single.pluginId, 'qoder');
    expect(launches.single.model, 'flash');
    expect(providers.pluginsToInstall, isEmpty);
  });

  test('when it cannot be installed it says so, and starts on no other '
      'model; Retry installs it anew', () async {
    kernel.prepare();
    await pumpEventQueue();
    manager.network.completeError(StateError('no network'));
    await pumpEventQueue();
    expect(kernel.health.status, KernelHealthStatus.failed);
    expect(kernel.health.missingPlugin, 'Qoder');
    expect(kernel.health.detail, contains('no network'));
    expect(kernel.model.selected, '@plugin:qoder/flash');
    expect(launches, isEmpty);
    expect(providers.pluginsToInstall, {'qoder'});

    manager.network = Completer()..complete();
    kernel.restart();
    await pumpEventQueue();
    expect(manager.asked, 2);
    expect(launches.single.pluginId, 'qoder');
  });

  test('installed from Settings meanwhile, it starts by itself', () async {
    kernel.prepare();
    await pumpEventQueue();
    manager.network.completeError(StateError('no network'));
    await pumpEventQueue();
    expect(kernel.health.missingPlugin, 'Qoder');

    manager.arrive();
    await pumpEventQueue();
    expect(launches.single.pluginId, 'qoder');
    expect(kernel.health.missingPlugin, isNull);
  });

  test('another model the user picks is gone on with', () async {
    kernel.prepare();
    await pumpEventQueue();
    manager.network.completeError(StateError('no network'));
    await pumpEventQueue();

    kernel.model.select('@other/one');
    await pumpEventQueue();
    expect(kernel.model.selected, '@other/one');
    expect(kernel.health.missingPlugin, isNull);
    // What it is reached with is read first.
    for (var i = 0; i < 100 && launches.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(launches.single.pluginId, isNull);
  });
}
