import 'dart:async';
import 'dart:io';

import 'package:bao_agent/bao_agent.dart';

import '../../bash_exe/bao_bash.dart';
import '../../models/launch_environment.dart';
import '../../models/model_provider.dart' show parseModelRef;
import '../../models/plugins/community_models.dart';
import '../../models/plugins/model_plugin_transport.dart' show ModelPluginSite;
import '../../models/plugins/plugin_preview.dart';
import '../../models/plugins/plugin_preview_session.dart';
import '../../models/proxy/translate/thinking.dart' show parseSuffix;
import '../../network/network_proxy_io.dart';
import '../../network/tls.dart';
import 'claude_code_transport.dart';
import 'claude_core_setting.dart';
import 'claude_environment.dart';
import 'core_ripgrep_io.dart';

/// A session on BaoCode's own core: package:bao_agent's engine in an
/// isolate of its own, speaking what the CLI speaks on its stdin and
/// stdout, started as [ClaudeLaunch] would start the CLI.
class DartCoreTransport implements ClaudeCodeTransport {
  DartCoreTransport._(this._agent, this._binding) {
    _agent.messages.listen(
      _messages.add,
      onDone: () {
        if (_messages.isClosed) return;
        _messages
          ..add(ClaudeExit.message(0, _agent.errors.join('\n')))
          ..close();
      },
    );
    _agent.exited.then((_) => _binding?.dispose());
  }

  final AgentIsolate _agent;
  final PluginPreviewAgentBinding? _binding;
  final StreamController<Map<String, Object?>> _messages =
      StreamController.broadcast();

  static Future<ClaudeCodeTransport> start(ClaudeLaunch launch) async {
    if (!Directory(launch.cwd).existsSync()) {
      throw ClaudeFolderGone(launch.cwd);
    }
    final options = await engineOptions(launch);
    final AgentIsolate agent;
    try {
      agent = await AgentIsolate.spawn(options);
    } on Object catch (error) {
      throw ClaudeUnavailable(
        'The built-in Claude Code core could not start',
        detail: '$error',
      );
    }
    final site = _previewSite(launch);
    if (site == null) return DartCoreTransport._(agent, null);
    final binding = _bindPreview(agent, site, launch);
    if (binding == null) {
      agent.close();
      await agent.exited.timeout(const Duration(seconds: 5), onTimeout: () {});
      throw const ClaudeUnavailable(pluginPreviewUnavailableMessage);
    }
    return DartCoreTransport._(agent, binding);
  }

  static ModelPluginSite? _previewSite(ClaudeLaunch launch) {
    final endpoint = Uri.tryParse(
      launch.env?[ClaudeModelVariables.baseUrl] ?? '',
    );
    if (endpoint != null &&
        endpoint.pathSegments.length >= 2 &&
        endpoint.pathSegments.first == 'p') {
      final site = communityModelSiteOfProvider(endpoint.pathSegments[1]);
      if (site != null) return site;
    }
    final model = launch.model ?? launch.env?[ClaudeModelVariables.model];
    return communityModelSiteOfProvider(parseModelRef(model)?.provider);
  }

  static String _previewModel(ClaudeLaunch launch) {
    final raw = (launch.model ?? launch.env?[ClaudeModelVariables.model] ?? '')
        .trim();
    final name = parseModelRef(raw)?.model ?? raw;
    return parseSuffix(name.trim()).modelName.trim();
  }

  static PluginPreviewAgentBinding? _bindPreview(
    AgentIsolate agent,
    ModelPluginSite site,
    ClaudeLaunch launch,
  ) {
    if (!communityModelSiteEnabled(site)) return null;
    final session = CommunityModels.instance.current;
    if (session == null) return null;
    final model = _previewModel(launch);
    if (model.isEmpty) return null;
    final selection = session.memorySelection();
    try {
      final provider = selection.provider(pluginPreviewProviderId(site));
      if (provider == null) return null;
      return session.bindAgent(
        provider: provider,
        model: model,
        send: agent.write,
      );
    } finally {
      selection.dispose();
    }
  }

  static Map<String, Object?> _previewSettings(ClaudeLaunch launch) {
    final settings = launch.settings;
    final existing = settings['env'];
    final env = <String, Object?>{
      if (existing is Map)
        for (final entry in existing.entries) '${entry.key}': entry.value,
      ...pluginPreviewAgentEnvironment,
    };
    return {...settings, 'env': env};
  }

  /// [launch] as the engine's options: the environment the CLI would run
  /// in, its command line's flags as options.
  static Future<EngineOptions> engineOptions(ClaudeLaunch launch) async {
    final base = await ClaudeEnvironment.of();
    // The proxy as it is now: Clash may have been turned on since.
    final proxy = await NetworkProxy.instance.environment();
    final environment = <String, String>{...base, ...proxy};
    // A provider's session: none of the user's own model setup.
    if (launch.env != null) {
      for (final name in ClaudeModelVariables.inherited) {
        environment.remove(name);
      }
    }
    environment
      ..addAll(ClaudeLaunch.environment)
      ..addAll(ClaudeEnvironment.stateDirectory(base));
    await CoreRipgrep.addTo(environment);
    // Its commands run in the shell Settings → General → Command Line
    // picks (Windows): BaoCode Bash where installed, unless another.
    environment.addAll(BaoBash.coreEnvironment());
    final previewSite = _previewSite(launch);
    if (previewSite != null) {
      environment.addAll(pluginPreviewAgentEnvironment);
    }
    final instructions = launch.instructions;
    final customPrompt = launch.ownPrompt ? null : CoreSystemPrompt.current();
    final appendedParts = [
      ClaudeLaunch.appendedSystemPrompt,
      ?customPrompt?.appended,
      if (instructions != null && instructions.isNotEmpty) instructions,
    ];
    return EngineOptions(
      cwd: launch.cwd,
      resume: launch.resume,
      model: launch.model,
      permissionMode: launch.permissionMode,
      effort: launch.effort,
      thinkingDisplay: ClaudeLaunch.thinkingDisplay,
      autocompact: launch.autocompact,
      persist: launch.persist,
      directories: launch.directories,
      flagSettings: previewSite == null
          ? launch.settings
          : _previewSettings(launch),
      sdkServers: launch.sdkServers,
      // The app's servers' tools offered as well.
      tools: switch (launch.tools) {
        final tools? => [
          ...tools,
          for (final server in launch.sdkServers) 'mcp__$server',
        ],
        null => null,
      },
      // Only the app's servers then, as the CLI's --strict-mcp-config.
      strictMcpConfig: launch.tools != null && !launch.userServers,
      systemPrompt: launch.ownPrompt ? instructions ?? '' : null,
      coreSystemPrompt: customPrompt?.coreOverride,
      appendSystemPrompt: launch.ownPrompt ? null : appendedParts.join('\n\n'),
      environment: environment,
      // The machine's own certificates, as the app's requests trust them:
      // the core bundles Mozilla's roots alone.
      rootCertificates: pemCertificates(await systemCertificatesPem()),
    );
  }

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  void write(Map<String, Object?> message) {
    final binding = _binding;
    if (binding != null) {
      binding.write(message);
    } else {
      _agent.write(message);
    }
  }

  @override
  void close() {
    _binding?.dispose();
    _agent.close();
  }

  @override
  Future<void> get exited => _agent.exited;
}
