import 'dart:async';

import 'model_plugin_host.dart';
import 'plugin_preview.dart';

/// Bridges the preview channel to explicitly injected isolated plugin hosts.
///
/// Callers supply one host per site, each with its own isolation launcher.
/// Missing hosts or hosts without a launcher fail closed; there is no default
/// wiring and no production entry point.
class PluginPreviewHostResponder implements PluginPreviewResponder {
  PluginPreviewHostResponder({
    required Map<ModelPluginSite, ModelPluginHost> hosts,
  }) : _hosts = _validated(hosts);

  final Map<ModelPluginSite, ModelPluginHost> _hosts;
  bool _closed = false;
  Future<void>? _closing;

  static const _forwardedChatFields = {
    'messages',
    'stream_options',
    'tools',
    'tool_choice',
    'parallel_tool_calls',
    'max_tokens',
    'max_completion_tokens',
    'temperature',
    'top_p',
    'stop',
    'n',
    'presence_penalty',
    'frequency_penalty',
    'seed',
    'response_format',
    'reasoning_effort',
    'logprobs',
    'top_logprobs',
  };

  static const _closedException = ModelPluginException(
    ModelPluginFailure.closed,
    'The plugin preview host responder is closed.',
  );
  static const _missingHostException = ModelPluginException(
    ModelPluginFailure.isolationUnavailable,
    'No plugin host is available for the preview site.',
  );
  static const _invalidModelException = ModelPluginException(
    ModelPluginFailure.invalidConfiguration,
    'The preview body model does not match the selected model.',
  );
  static const _invalidStreamException = ModelPluginException(
    ModelPluginFailure.invalidConfiguration,
    'The preview body must request a stream.',
  );

  static Map<ModelPluginSite, ModelPluginHost> _validated(
    Map<ModelPluginSite, ModelPluginHost> hosts,
  ) {
    final copy = <ModelPluginSite, ModelPluginHost>{};
    final assigned = <ModelPluginHost>{};
    for (final entry in hosts.entries) {
      final host = entry.value;
      if (host.site != entry.key) {
        throw ArgumentError.value(
          entry.key,
          'hosts',
          'The supplied host belongs to ${host.site.wireName}.',
        );
      }
      if (!assigned.add(host)) {
        throw ArgumentError.value(
          entry.key,
          'hosts',
          'A plugin host cannot be shared between sites.',
        );
      }
      copy[entry.key] = host;
    }
    return Map.unmodifiable(copy);
  }

  @override
  Stream<List<int>> respond(PluginPreviewRequest request) {
    if (_closed) return Stream<List<int>>.error(_closedException);
    final body = request.body;
    if (body['model'] != request.model) {
      return Stream<List<int>>.error(_invalidModelException);
    }
    if (body['stream'] != true) {
      return Stream<List<int>>.error(_invalidStreamException);
    }
    final host = _hosts[request.site];
    if (host == null || host.site != request.site) {
      return Stream<List<int>>.error(_missingHostException);
    }
    final outgoing = <String, Object?>{
      'model': request.model,
      'stream': true,
      for (final field in _forwardedChatFields)
        if (body.containsKey(field) && body[field] != null) field: body[field],
    };
    return host.chat(outgoing);
  }

  /// Closes every held host. Safe to call more than once.
  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    _closed = true;
    final closing = Future.wait<void>([
      for (final host in _hosts.values) host.close(),
    ]).then((_) {});
    _closing = closing;
    return closing;
  }
}
