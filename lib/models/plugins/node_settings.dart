/// [NodeMode] is how [NodeRuntimeResolver] picks a Node runtime.
enum NodeMode { auto, system, managed, custom }

/// The user-level Node runtime preferences (`modelPlugins.nodeMode` and
/// `modelPlugins.nodePath`), never taken from a workspace.
class NodeRuntimeSettings {
  const NodeRuntimeSettings({this.mode = NodeMode.auto, this.path});

  static const modeKey = 'modelPlugins.nodeMode';
  static const pathKey = 'modelPlugins.nodePath';

  factory NodeRuntimeSettings.fromMap(Map<String, Object?> settings) {
    final mode = switch (settings[modeKey]) {
      final String value => switch (value.trim().toLowerCase()) {
        'system' => NodeMode.system,
        'managed' => NodeMode.managed,
        'custom' => NodeMode.custom,
        _ => NodeMode.auto,
      },
      _ => NodeMode.auto,
    };
    final path = switch (settings[pathKey]) {
      final String value when value.trim().isNotEmpty => value.trim(),
      _ => null,
    };
    return NodeRuntimeSettings(mode: mode, path: path);
  }

  final NodeMode mode;

  /// A preferred path in `auto`, the only path in `custom`.
  final String? path;
}
