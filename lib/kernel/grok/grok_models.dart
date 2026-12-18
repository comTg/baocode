import '../../models/upstream.dart';

/// The models and reasoning efforts Grok Build advertises over ACP.
///
/// `initialize` carries the rich catalog (`_meta.modelState`), while a
/// session's `models` and `configOptions` describe the live selectors. Both
/// are read here without a hardcoded model list.
class GrokCatalog {
  const GrokCatalog({
    required this.models,
    this.current,
    this.currentEffort,
    this.reasoningConfigId = 'reasoning_effort',
    this.reasoningOptions = const [],
    this.effortsByModel = const {},
  });

  final List<RemoteModel> models;
  final String? current;
  final String? currentEffort;
  final String reasoningConfigId;
  final List<String> reasoningOptions;
  final Map<String, Map<String, String>> effortsByModel;

  /// Reads `initialize`'s `_meta.modelState` (or bare `modelState`).
  static GrokCatalog? readInitialize(Map<String, Object?> hello) {
    final meta = _map(hello['_meta']);
    final state = _map(meta['modelState'] ?? hello['modelState']);
    final rows = state['availableModels'];
    if (rows is! List) return null;
    final models = <RemoteModel>[];
    final efforts = <String, Map<String, String>>{};
    for (final raw in rows) {
      final row = _map(raw);
      final id = _string(row['modelId']) ?? _string(row['id']);
      if (id == null) continue;
      final rowMeta = _map(row['_meta']);
      final tokenCount =
          _int(rowMeta['totalContextTokens']) ??
          _int(row['totalContextTokens']) ??
          _int(row['contextWindow']);
      final map = _readEfforts(rowMeta['reasoningEfforts']);
      efforts[id] = map;
      models.add(
        RemoteModel(
          id,
          label: _string(row['name']),
          contextWindow: tokenCount,
          efforts: map.keys.toList(),
        ),
      );
    }
    if (models.isEmpty) return null;
    final current = _string(state['currentModelId']);
    final selected = current ?? models.first.id;
    return GrokCatalog(
      models: models,
      current: selected,
      currentEffort: _firstKey(efforts[selected]),
      reasoningOptions: const [],
      effortsByModel: efforts,
    );
  }

  /// Merges a session response (or config update) over [base].
  ///
  /// `configOptions`' `reasoning_effort` selector describes only the current
  /// model: it is never spread over the other models' own effort lists.
  static GrokCatalog? readSession(
    Map<String, Object?> session, {
    GrokCatalog? base,
  }) {
    String? configModel;
    String? configReasoningId;
    String? configReasoning;
    var configReasoningValues = const <String>[];
    final selectors = <String, RemoteModel>{};

    if (session['configOptions'] case final List<Object?> configs) {
      for (final raw in configs) {
        final config = _map(raw);
        if (config['type'] != 'select') continue;
        final id = _string(config['id']);
        if (id == null) continue;
        if (config['category'] == 'model' || id == 'model') {
          configModel = _string(config['currentValue']);
          _addSelectModels(selectors, config['options']);
        } else if (id == 'reasoning_effort' ||
            id == 'effort' ||
            id.endsWith('_effort') ||
            config['category'] == 'reasoning' ||
            config['category'] == 'reasoning_effort' ||
            config['category'] == 'thought_level') {
          configReasoningId = id;
          configReasoning = _string(config['currentValue']);
          configReasoningValues = _selectValues(config['options']);
        }
      }
    }

    final sessionModels = <RemoteModel>[];
    final sessionEfforts = <String, Map<String, String>>{};
    final state = _map(session['models']);
    final listed =
        state['availableModels'] ??
        session['availableModels'] ??
        _map(session['modelState'])['availableModels'];
    if (listed is List) {
      for (final raw in listed) {
        final row = _map(raw);
        final id = _string(row['modelId']) ?? _string(row['id']);
        if (id == null) continue;
        final meta = _map(row['_meta']);
        final map = _readEfforts(meta['reasoningEfforts']);
        if (map.isNotEmpty) sessionEfforts[id] = map;
        sessionModels.add(
          RemoteModel(
            id,
            label: _string(row['name']),
            contextWindow:
                _int(meta['totalContextTokens']) ??
                _int(row['totalContextTokens']) ??
                _int(row['contextWindow']),
          ),
        );
      }
    }
    final current =
        _string(state['currentModelId']) ?? configModel ?? base?.current;

    if (base == null && sessionModels.isEmpty && selectors.isEmpty) return null;

    final baseById = {
      for (final model in base?.models ?? const <RemoteModel>[])
        model.id: model,
    };
    final order = [
      for (final model in sessionModels) model.id,
      for (final id in selectors.keys)
        if (!sessionModels.any((m) => m.id == id)) id,
    ];
    final chosenIds = order.isNotEmpty
        ? order
        : [for (final model in base?.models ?? const <RemoteModel>[]) model.id];
    if (chosenIds.isEmpty) return null;
    final selected = current ?? chosenIds.first;

    final efforts = <String, Map<String, String>>{
      for (final entry in (base?.effortsByModel ?? const {}).entries)
        entry.key: Map<String, String>.from(entry.value),
    };
    for (final entry in sessionEfforts.entries) {
      (efforts[entry.key] ??= <String, String>{}).addAll(entry.value);
    }
    if (configReasoningValues.isNotEmpty &&
        (efforts[selected]?.isEmpty ?? true)) {
      efforts[selected] = {
        for (final value in configReasoningValues) value: value,
      };
    }

    final models = <RemoteModel>[];
    for (final id in chosenIds) {
      final known = baseById[id];
      final listedRow = sessionModels.where((m) => m.id == id).firstOrNull;
      final selector = selectors[id];
      final label = listedRow?.label ?? selector?.label ?? known?.label;
      final window = listedRow?.contextWindow ?? known?.contextWindow;
      final modelEfforts = efforts[id] ?? const <String, String>{};
      final levels = modelEfforts.isNotEmpty
          ? modelEfforts.keys.toList()
          : known?.efforts ?? const <String>[];
      models.add(
        RemoteModel(id, label: label, contextWindow: window, efforts: levels),
      );
    }

    final sameModel = selected == base?.current;
    final currentEffort =
        configReasoning ??
        (base != null && configReasoningId == null && sameModel
            ? base.currentEffort
            : null) ??
        _firstKey(efforts[selected]);
    return GrokCatalog(
      models: models,
      current: selected,
      currentEffort: currentEffort,
      reasoningConfigId:
          configReasoningId ?? base?.reasoningConfigId ?? 'reasoning_effort',
      reasoningOptions: configReasoningValues.isNotEmpty
          ? configReasoningValues
          : sameModel
          ? base?.reasoningOptions ?? const []
          : const [],
      effortsByModel: efforts,
    );
  }

  List<String> effortsFor(String model) =>
      models.where((m) => m.id == model).firstOrNull?.efforts ?? const [];

  /// The wire value for [effort] on [model], or null when not advertised.
  String? wireEffort(String? model, String effort) {
    final selected = model ?? current;
    final wanted = effort.toLowerCase();
    String? match(Iterable<String> values) {
      for (final value in values) {
        if (value.toLowerCase() == wanted) return value;
      }
      return null;
    }

    final known = selected == null ? null : effortsByModel[selected];
    if (known != null && known.isNotEmpty) {
      for (final entry in known.entries) {
        if (entry.key.toLowerCase() == wanted ||
            entry.value.toLowerCase() == wanted) {
          return entry.value;
        }
      }
      return null;
    }
    final levels = selected == null ? const <String>[] : effortsFor(selected);
    if (levels.isNotEmpty) return match(levels);
    if (model == null || model == current) return match(reasoningOptions);
    return null;
  }

  static void _addSelectModels(Map<String, RemoteModel> into, Object? options) {
    if (options is! List) return;
    for (final raw in options) {
      final row = _map(raw);
      final value = _string(row['value']);
      if (value != null) {
        into[value] = RemoteModel(value, label: _string(row['name']));
      } else if (row['options'] is List) {
        _addSelectModels(into, row['options']);
      }
    }
  }

  static List<String> _selectValues(Object? options) {
    final values = <String>[];
    void visit(Object? rows) {
      if (rows is! List) return;
      for (final raw in rows) {
        final row = _map(raw);
        final value = _string(row['value']);
        if (value != null) {
          if (!values.contains(value)) values.add(value);
        } else if (row['options'] is List) {
          visit(row['options']);
        }
      }
    }

    visit(options);
    return values;
  }

  static Map<String, String> _readEfforts(Object? rows) {
    final map = <String, String>{};
    for (final rawEffort in rows is List ? rows : const []) {
      final effort = _map(rawEffort);
      final wire = _string(effort['value']) ?? _string(effort['id']);
      if (wire != null) map[wire] = wire;
    }
    return map;
  }

  static String? _firstKey(Map<String, String>? map) {
    if (map == null || map.isEmpty) return null;
    return map.keys.first;
  }

  static Map<String, Object?> _map(Object? value) =>
      value is Map ? value.cast<String, Object?>() : const {};

  static String? _string(Object? value) =>
      value is String && value.isNotEmpty ? value : null;

  static int? _int(Object? value) => switch (value) {
    final int number => number,
    final num number => number.round(),
    _ => null,
  };
}
