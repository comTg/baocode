import 'stay_awake.dart';

StayAwake platformStayAwake() => const _None();

class _None implements StayAwake {
  const _None();

  @override
  void start() {}

  @override
  void stop() {}
}
