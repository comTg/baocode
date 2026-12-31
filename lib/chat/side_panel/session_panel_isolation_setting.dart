import 'package:flutter/foundation.dart' show Listenable;

/// Whether single-pane side panel and bottom terminal visibility are kept
/// independently per conversation: the `chat.isolatePanelVisibilityPerSession`
/// setting, on unless set to false.
abstract final class SessionPanelIsolationSetting {
  static const settingKey = 'chat.isolatePanelVisibilityPerSession';

  /// Written when off; on, the setting is left out.
  static const off = false;

  /// On unless set to false.
  static bool enabled(Object? setting) => setting != off;

  /// The setting as it is now, what tells it changed, and what sets it;
  /// main() points them at settings.json.
  static bool Function() current = () => false;
  static Listenable? changes;
  static void Function(bool value)? write;
}
