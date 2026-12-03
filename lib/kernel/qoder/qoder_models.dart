import '../../models/upstream.dart';

/// The standard model selector, or the older ACP session model state.
class QoderModels {
  const QoderModels(this.available, this.current, {this.configId});

  static const automatic = RemoteModel('auto', label: 'CLI default');

  final List<RemoteModel> available;
  final String? current;
  final String? configId;

  static QoderModels? read(Map<String, Object?> session) {
    if (session['configOptions'] case final List<Object?> configs) {
      for (final config in configs) {
        if (config
            case {
              'id': final String id,
              'category': 'model',
              'type': 'select',
              'options': final List<Object?> options,
            }
            when id.isNotEmpty) {
          final models = <String, RemoteModel>{};
          void add(List<Object?> rows) {
            for (final row in rows) {
              if (row case {'value': final String value}
                  when value.isNotEmpty) {
                models[value] = RemoteModel(value, label: _name(row));
              } else if (row case {'options': final List<Object?> group}) {
                add(group);
              }
            }
          }

          add(options);
          return QoderModels(
            models.values.toList(),
            _string(config['currentValue']),
            configId: id,
          );
        }
      }
    }
    if (session['models'] case final Map<Object?, Object?> models) {
      return QoderModels([
        if (models['availableModels'] case final List<Object?> available)
          for (final row in available)
            if (row case {'modelId': final String id} when id.isNotEmpty)
              RemoteModel(id, label: _name(row)),
      ], _string(models['currentModelId']));
    }
    return null;
  }

  static String? _name(Object? row) => row is Map ? _string(row['name']) : null;

  static String? _string(Object? value) =>
      value is String && value.isNotEmpty ? value : null;
}
