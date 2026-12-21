import 'dart:convert';

import '../model_provider.dart';
import '../model_providers.dart';
import 'model_plugin_transport.dart' show ModelPluginSite;

/// Reserved ids of the in-memory community plugin preview upstreams.
const pluginPreviewQoderId = 'baocode-plugin-preview-qoder';
const pluginPreviewQoderCnId = 'baocode-plugin-preview-qoder-cn';

/// Bounded catalog size, matching the offline v2 channel.
const pluginPreviewMaxCatalogModels = 64;

/// Environment every preview agent is spawned with: gateway hints, and no
/// client retries so a possibly delivered tool result is never sent again.
const pluginPreviewAgentEnvironment = <String, String>{
  'CLAUDE_CODE_GATEWAY_HINT_HEADERS': '1',
  'CLAUDE_CODE_MAX_RETRIES': '0',
};

/// Fixed, sanitized messages for preview failures.
const pluginPreviewUnavailableMessage =
    'The community plugin preview is not available';
const pluginPreviewModelMessage =
    'The model is not offered by the community plugin preview';
const pluginPreviewStreamOnlyMessage =
    'The community plugin preview answers streams only';
const pluginPreviewFailedMessage = 'The community plugin preview failed';

final RegExp _modelIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$');
final RegExp _controlChars = RegExp(r'[\x00-\x1f\x7f]');

bool _validLabel(String value) =>
    value.trim().isNotEmpty &&
    value.length <= 128 &&
    !_controlChars.hasMatch(value) &&
    utf8.encode(value).length <= 512;

String pluginPreviewProviderId(ModelPluginSite site) => switch (site) {
  ModelPluginSite.qoder => pluginPreviewQoderId,
  ModelPluginSite.qoderCn => pluginPreviewQoderCnId,
};

String pluginPreviewProviderName(ModelPluginSite site) => switch (site) {
  ModelPluginSite.qoder => 'Qoder（社区插件）',
  ModelPluginSite.qoderCn => 'Qoder CN（社区插件）',
};

bool isPluginPreviewProviderId(String? id) =>
    id == pluginPreviewQoderId || id == pluginPreviewQoderCnId;

/// One synthetic model in a preview catalog, following the offline v2
/// catalog model shape and bounds.
class PluginPreviewModel {
  const PluginPreviewModel({
    required this.id,
    required this.label,
    this.available = true,
  });

  final String id;
  final String label;
  final bool available;
}

/// A site's synthetic model catalog, as synchronized or not. Only a catalog
/// explicitly marked [synced] with valid, unique models is selectable.
class PluginPreviewCatalog {
  const PluginPreviewCatalog({required this.synced, required this.models});

  const PluginPreviewCatalog.unsynchronized()
    : synced = false,
      models = const [];

  final bool synced;
  final List<PluginPreviewModel> models;
}

/// An OpenAI Chat Completions request handed to the simulated channel.
class PluginPreviewRequest {
  const PluginPreviewRequest({
    required this.site,
    required this.model,
    required this.body,
  });

  final ModelPluginSite site;
  final String model;
  final Map<String, Object?> body;
}

/// Explicitly injected simulated channel. This file has no network
/// implementation; callers supply one for tests or previews.
abstract interface class PluginPreviewResponder {
  /// Raw OpenAI Chat Completions SSE bytes for [request].
  Stream<List<int>> respond(PluginPreviewRequest request);
}

/// A bound preview site. Only [PluginPreviewRegistry] creates these, and
/// the proxy checks the bound [ModelProvider] by identity.
class PluginPreviewBinding {
  PluginPreviewBinding._(this.site, this._catalog, this._responder);

  final ModelPluginSite site;
  final _PreviewCatalog _catalog;
  final PluginPreviewResponder _responder;
  ModelProvider? _provider;
  bool _enabled = true;
  bool _retired = false;
  int _epoch = 0;

  bool get enabled => _enabled;

  /// The exact provider object from the latest selection snapshot.
  ModelProvider? get provider => _provider;

  bool allowsModel(String modelId) {
    final provider = _provider;
    if (_retired || !_enabled || !_catalog.synced || provider == null) {
      return false;
    }
    final entry = _catalog.byId[modelId];
    if (entry == null || !entry.available) return false;
    final model = provider.model(modelId);
    return model != null && model.enabled && !model.kind.generatesImages;
  }

  Stream<List<int>> respond({
    required String modelId,
    required Map<String, Object?> body,
  }) {
    if (_retired || !_enabled || _provider == null) {
      return Stream<List<int>>.error(
        StateError(pluginPreviewUnavailableMessage),
      );
    }
    return _responder.respond(
      PluginPreviewRequest(
        site: site,
        model: modelId,
        body: Map.unmodifiable(body),
      ),
    );
  }

  void _retire() {
    _retired = true;
    _enabled = false;
    _provider = null;
    _epoch++;
  }
}

class _IssuedBinding {
  const _IssuedBinding(this.binding, this.epoch);

  final PluginPreviewBinding binding;
  final int epoch;
}

class _PreviewCatalog {
  _PreviewCatalog({
    required this.synced,
    required List<PluginPreviewModel> models,
  }) : entries = _validated(synced ? models : const []);

  final bool synced;
  final List<PluginPreviewModel> entries;
  late final Map<String, PluginPreviewModel> byId = {
    for (final entry in entries) entry.id: entry,
  };

  static List<PluginPreviewModel> _validated(List<PluginPreviewModel> models) {
    if (models.length > pluginPreviewMaxCatalogModels) return const [];
    final seen = <String>{};
    final entries = <PluginPreviewModel>[];
    for (final model in models) {
      if (!_modelIdPattern.hasMatch(model.id) || !_validLabel(model.label)) {
        return const [];
      }
      if (!seen.add(model.id)) return const [];
      entries.add(model);
    }
    return List.unmodifiable(entries);
  }
}

/// Pure in-memory preview registry, explicitly injected into ModelProxy.
/// It never reads settings or stores credentials.
class PluginPreviewRegistry {
  PluginPreviewRegistry({
    required this.responder,
    Map<ModelPluginSite, PluginPreviewCatalog> catalogs = const {},
    this._retainHistoricalProviders = false,
  }) {
    for (final MapEntry(key: site, value: catalog) in catalogs.entries) {
      bind(site, catalog);
    }
  }

  final PluginPreviewResponder responder;
  final bool _retainHistoricalProviders;
  final Map<ModelPluginSite, PluginPreviewBinding> _bindings = {};
  final Expando<_IssuedBinding> _issuedBindings = Expando<_IssuedBinding>();

  /// Opens a fresh read-only selection snapshot: a [ModelProviders.memory]
  /// holding only the enabled sites' current catalogs. The exact provider
  /// objects deserialized by that store are the only ones bound to this
  /// registry; opening another snapshot, disabling or unbinding invalidates
  /// earlier identities. Callers refresh the snapshot after lifecycle
  /// changes so removed or disabled sites leave the selection source.
  ///
  /// With [retainHistoricalProviders], earlier provider objects of an
  /// unchanged binding remain valid through weak identity references, while
  /// rebinding, unbinding or disabling a site still retires its old objects.
  ModelProviders memorySelection() {
    final active = <ModelProvider>[
      for (final binding in _bindings.values)
        if (binding._enabled) _providerFor(binding.site, binding._catalog),
    ];
    final store = ModelProviders.memory(providers: active);
    final exact = <String, ModelProvider>{
      for (final provider in store.providers) provider.id: provider,
    };
    for (final binding in _bindings.values) {
      final provider = binding._enabled
          ? exact[pluginPreviewProviderId(binding.site)]
          : null;
      binding._provider = provider;
      if (provider != null && _retainHistoricalProviders) {
        _issuedBindings[provider] = _IssuedBinding(binding, binding._epoch);
      }
    }
    return store;
  }

  /// Read-only, enabled providers bound by the latest snapshot.
  List<ModelProvider> get providers => List.unmodifiable([
    for (final binding in _bindings.values)
      if (binding._enabled) ?binding._provider,
  ]);

  ModelProvider? providerFor(ModelPluginSite site) {
    final binding = _bindings[site];
    return binding != null && binding._enabled ? binding._provider : null;
  }

  /// The active binding for [provider], only for the exact provider object
  /// created by a valid selection snapshot for a reserved id.
  PluginPreviewBinding? bindingFor(ModelProvider provider) {
    final site = ModelPluginSite.values
        .where((site) => pluginPreviewProviderId(site) == provider.id)
        .firstOrNull;
    if (site == null) return null;
    final binding = _bindings[site];
    if (binding == null || !binding._enabled || binding._retired) return null;
    if (!provider.enabled || provider.protocol != ProviderProtocol.openaiChat) {
      return null;
    }
    if (identical(provider, binding._provider)) return binding;
    if (!_retainHistoricalProviders) return null;
    final issued = _issuedBindings[provider];
    if (issued == null ||
        !identical(issued.binding, binding) ||
        issued.epoch != binding._epoch) {
      return null;
    }
    return binding;
  }

  void bind(ModelPluginSite site, PluginPreviewCatalog catalog) {
    final previous = _bindings[site];
    if (previous != null) previous._retire();
    _bindings[site] = PluginPreviewBinding._(
      site,
      _PreviewCatalog(synced: catalog.synced, models: catalog.models),
      responder,
    );
  }

  void disable(ModelPluginSite site) {
    final binding = _bindings[site];
    if (binding == null) return;
    binding._enabled = false;
    binding._provider = null;
    binding._epoch++;
  }

  void enable(ModelPluginSite site) {
    final binding = _bindings[site];
    if (binding != null) binding._enabled = true;
  }

  void unbind(ModelPluginSite site) {
    final binding = _bindings.remove(site);
    binding?._retire();
  }

  static ModelProvider _providerFor(
    ModelPluginSite site,
    _PreviewCatalog catalog,
  ) {
    final models = <ProviderModel>[
      if (catalog.synced)
        for (final entry in catalog.entries)
          ProviderModel(
            id: entry.id,
            label: entry.label,
            enabled: entry.available,
          ),
    ];
    return ModelProvider(
      id: pluginPreviewProviderId(site),
      name: pluginPreviewProviderName(site),
      protocol: ProviderProtocol.openaiChat,
      // Reserved, never resolvable: the proxy intercepts the preview ids
      // before any HTTP client is created.
      baseUrl: 'https://baocode-plugin-preview.invalid/v1',
      enabled: true,
      models: List.unmodifiable(models),
      promptCacheKey: false,
    );
  }
}
