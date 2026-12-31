import 'stay_awake_stub.dart'
    if (dart.library.ffi) 'stay_awake_io.dart'
    as platform;

/// Keeps the computer from going to sleep by itself while it is on; the
/// screen may still turn off, and closing the lid still has it sleep.
abstract interface class StayAwake {
  /// This computer's; one that does nothing where it cannot be asked to.
  factory StayAwake.platform() => platform.platformStayAwake();

  void start();
  void stop();
}
