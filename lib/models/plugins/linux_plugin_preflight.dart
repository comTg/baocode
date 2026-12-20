import 'linux_plugin_sandbox.dart';
import 'model_plugin_transport.dart';
import 'node_runtime.dart';
import 'plugin_packages.dart';

/// Offline preflight for the approved plugin on Linux: starts a bubblewrap
/// sandboxed host with the pinned [runtime] and trusted [hostScriptPath],
/// asks the bundled host for the model catalog of both sites without any
/// account, and always closes the host. It never runs a bare Node executable.
class LinuxPluginPackagePreflight {
  LinuxPluginPackagePreflight({
    required this.runtime,
    required this.hostScriptPath,
    LinuxPluginSandbox? sandbox,
    this.handshakeTimeout = const Duration(seconds: 15),
    this.requestTimeout = const Duration(seconds: 30),
    this.idleTimeout = const Duration(seconds: 60),
    this.closeGrace = const Duration(seconds: 1),
  }) : sandbox = sandbox ?? LinuxPluginSandbox();

  final NodeRuntimeFound runtime;
  final String hostScriptPath;
  final LinuxPluginSandbox sandbox;
  final Duration handshakeTimeout;
  final Duration requestTimeout;
  final Duration idleTimeout;
  final Duration closeGrace;

  Future<void> call(PluginPreflightRequest request) {
    final preflight = PluginPackageCatalogPreflight(
      nodeExecutable: runtime.executable,
      hostScriptPath: hostScriptPath,
      launcher: _LinuxPluginSandboxLauncher(
        sandbox: sandbox,
        runtime: runtime,
        hostScriptPath: hostScriptPath,
      ),
      handshakeTimeout: handshakeTimeout,
      requestTimeout: requestTimeout,
      idleTimeout: idleTimeout,
      closeGrace: closeGrace,
    );
    return preflight.call(request);
  }
}

class _LinuxPluginSandboxLauncher implements ModelPluginLauncher {
  _LinuxPluginSandboxLauncher({
    required this.sandbox,
    required this.runtime,
    required this.hostScriptPath,
  });

  final LinuxPluginSandbox sandbox;
  final NodeRuntimeFound runtime;
  final String hostScriptPath;

  @override
  Future<ModelPluginProcess> launch(ModelPluginProcessSpec spec) async {
    final process = await sandbox.start(
      runtime: runtime,
      hostPath: hostScriptPath,
      packageDir: spec.packageDirectory,
      version: spec.packageVersion,
      site: spec.site.wireName,
    );
    return ModelPluginProcess.fromProcess(process);
  }
}
