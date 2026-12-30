import 'package:flutter/foundation.dart';

import 'login_item_stub.dart'
    if (dart.library.io) 'login_item_io.dart'
    as platform;

/// Why the app could not be set to start as the user signs in, or not to,
/// in words to show.
class LoginItemException implements Exception {
  const LoginItemException(this.message);

  final String message;

  @override
  String toString() => 'LoginItemException: $message';
}

/// The app started as the user signs in, to wait in the tray
/// ([CodeArgs.backgroundFlag]) for its scheduled tasks and phones. The
/// system's own record says whether it is: it can be turned off there too
/// (Task Manager, System Settings).
abstract final class LoginItem {
  /// Whether it can be: the desktop app, where it has a tray; not a build
  /// from the source, which would start in the installed app's place.
  static bool get supported => _installer != null;

  static Future<bool> isOn() async => await _installer?.isOn() ?? false;

  /// Throws a [LoginItemException] when it cannot.
  static Future<void> set(bool on) async {
    final installer = _installer;
    if (installer == null) {
      throw const LoginItemException('Not available here.');
    }
    await (on ? installer.install() : installer.uninstall());
  }

  /// In place of the platform's, under test.
  @visibleForTesting
  static LoginItemInstaller? debugInstaller;

  static LoginItemInstaller? get _installer =>
      debugInstaller ?? (kDebugMode ? null : platform.platformLoginItem());
}

/// What keeps the record on one platform (see login_item_io.dart).
abstract interface class LoginItemInstaller {
  Future<bool> isOn();
  Future<void> install();
  Future<void> uninstall();
}
