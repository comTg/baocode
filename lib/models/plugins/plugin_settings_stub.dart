import 'plugin_settings.dart';

PluginSettingsService createModelPluginSettingsService() =>
    const _UnsupportedPluginSettingsService();

class _UnsupportedPluginSettingsService implements PluginSettingsService {
  const _UnsupportedPluginSettingsService();

  @override
  bool get isolationSupported => false;

  @override
  Future<bool> isolatorAvailable() async => false;

  @override
  Future<PluginPackageState> status() => _unsupported();

  @override
  Future<PluginNodeCheck> checkNode({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
  }) => _unsupported();

  @override
  Future<void> prepareManagedNode({
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) => _unsupported();

  @override
  Future<PluginPackageState> install(
    String version, {
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) => _unsupported();

  @override
  Future<PluginPackageState> update({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) => _unsupported();

  @override
  Future<PluginPackageState> rollback({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    Future<void>? cancel,
  }) => _unsupported();

  @override
  Future<PluginPackageState> checkInstalled({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    Future<void>? cancel,
  }) => _unsupported();

  @override
  Future<PluginPackageState> setLock(String? version) => _unsupported();

  Future<T> _unsupported<T>() async => throw const PluginSettingsException(
    PluginSettingsFailure.unsupportedPlatform,
  );
}
