import 'node_settings.dart';

export 'node_settings.dart' show NodeMode, NodeRuntimeSettings;

/// Mirrors `modelPluginPackageName`; duplicated here because this file is
/// compiled for web, where `model_plugin_transport.dart` is not available.
const communityModelPluginPackageName = '@magpie-community/opencode-qoder-auth';

const supportedPluginNodeVersion = '24.24.0';

enum PluginNodeSource { preferred, custom, system, managed, downloaded }

enum PluginNodeIssueKind {
  notFound,
  rejected,
  untrusted,
  probeFailed,
  incompatible,
  changed,
  needsDownload,
  managedFailed,
  installFailed,
}

class PluginNodeIssue {
  const PluginNodeIssue(this.kind, {this.source, this.path});

  final PluginNodeIssueKind kind;
  final PluginNodeSource? source;
  final String? path;
}

class PluginNodeCheck {
  const PluginNodeCheck.available({
    required PluginNodeSource this.source,
    required String this.executable,
    required String this.version,
  }) : available = true,
       issues = const [],
       needsInstall = false;

  const PluginNodeCheck.unavailable({
    this.issues = const [],
    this.needsInstall = false,
  }) : available = false,
       source = null,
       executable = null,
       version = null;

  final bool available;
  final PluginNodeSource? source;
  final String? executable;
  final String? version;
  final List<PluginNodeIssue> issues;
  final bool needsInstall;
}

class PluginPackageState {
  const PluginPackageState({
    required this.current,
    required this.latestApproved,
    required this.locked,
    required this.previous,
  });

  final String? current;
  final String latestApproved;
  final String? locked;
  final String? previous;

  bool get installed => current != null;
  bool get isLocked => locked != null;
  bool get updateAvailable => current != null && current != latestApproved;
  bool get canRollback => previous != null;
}

enum PluginSettingsFailure {
  unsupportedPlatform,
  sandboxUnavailable,
  nodeUnavailable,
  nodeInstallFailed,
  notInstalled,
  cancelled,
  downloadFailed,
  verificationFailed,
  preflightFailed,
  locked,
  noPrevious,
  ioFailed,
  unknown,
}

class PluginSettingsException implements Exception {
  const PluginSettingsException(this.failure);

  final PluginSettingsFailure failure;

  bool get cancelled => failure == PluginSettingsFailure.cancelled;

  @override
  String toString() => 'PluginSettingsException(${failure.name})';
}

/// The community model plugin settings' operations. Implemented natively for
/// Windows and Linux and by an always-refusing stub elsewhere.
abstract interface class PluginSettingsService {
  bool get isolationSupported;

  Future<bool> isolatorAvailable();

  Future<PluginPackageState> status();

  Future<PluginNodeCheck> checkNode({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
  });

  Future<void> prepareManagedNode({
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  });

  Future<PluginPackageState> install(
    String version, {
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  });

  Future<PluginPackageState> update({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  });

  Future<PluginPackageState> rollback({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    Future<void>? cancel,
  });

  Future<PluginPackageState> checkInstalled({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    Future<void>? cancel,
  });

  Future<PluginPackageState> setLock(String? version);
}
