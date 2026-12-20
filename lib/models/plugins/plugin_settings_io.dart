import 'dart:async';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

import 'linux_plugin_preflight.dart';
import 'managed_node.dart';
import 'node_release.dart';
import 'node_runtime.dart';
import 'plugin_packages.dart';
import 'plugin_settings.dart';
import 'windows_plugin_sandbox.dart';

const _hostAsset = 'assets/model_plugins/host.mjs';
const _bwrapPath = '/usr/bin/bwrap';
const _nodePhaseShare = 0.5;

PluginSettingsService createModelPluginSettingsService() =>
    _IoPluginSettingsService();

class _IoPluginSettingsService implements PluginSettingsService {
  @override
  bool get isolationSupported {
    if (!Platform.isWindows && !Platform.isLinux) return false;
    final release = NodeRelease.forAbi(Abi.current());
    return release != null &&
        release.os == (Platform.isWindows ? 'windows' : 'linux');
  }

  @override
  Future<bool> isolatorAvailable() async {
    if (!isolationSupported) return false;
    if (Platform.isWindows) {
      return windowsPluginSandboxHelperAvailable;
    }
    if (Platform.isLinux) {
      final type = FileSystemEntity.typeSync(_bwrapPath, followLinks: true);
      if (type != FileSystemEntityType.file) return false;
      try {
        return (FileStat.statSync(_bwrapPath).mode & 0x49) != 0;
      } on FileSystemException {
        return false;
      }
    }
    return false;
  }

  @override
  Future<PluginPackageState> status() async {
    try {
      return _mapStatus(await _localManager().status());
    } on PluginPackageException catch (error) {
      throw _mapPackageException(error);
    } on Object {
      throw const PluginSettingsException(PluginSettingsFailure.ioFailed);
    }
  }

  @override
  Future<PluginNodeCheck> checkNode({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
  }) async {
    try {
      final release = NodeRelease.forAbi(Abi.current());
      if (release == null) return const PluginNodeCheck.unavailable();
      final managed = ManagedNode(release: release);
      final resolver = NodeRuntimeResolver(
        settings: _nodeSettings(node),
        approvedSha256: {release.executableSha256},
        installed: managed.installed,
        allowDownload: false,
        projectDirectories: projectDirectories,
      );
      final resolution = await resolver.resolve();
      switch (resolution) {
        case NodeRuntimeFound():
          return PluginNodeCheck.available(
            source: _mapSource(resolution.source),
            executable: resolution.executable,
            version: resolution.version,
          );
        case NodeRuntimeUnavailable():
          return PluginNodeCheck.unavailable(
            issues: [
              for (final failure in resolution.failures)
                PluginNodeIssue(
                  _mapIssue(failure.kind),
                  source: failure.source == null
                      ? null
                      : _mapSource(failure.source!),
                  path: failure.path,
                ),
            ],
            needsInstall: resolution.needsInstall,
          );
      }
    } on PluginSettingsException {
      rethrow;
    } on Object {
      return const PluginNodeCheck.unavailable(
        issues: [PluginNodeIssue(PluginNodeIssueKind.probeFailed)],
      );
    }
  }

  @override
  Future<void> prepareManagedNode({
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    final release = _requireRelease();
    final guard = _CancelGuard(cancel);
    try {
      await guard.check();
      await ManagedNode(release: release)
          .install(onProgress: onProgress, cancel: cancel);
      await guard.check();
    } on PluginSettingsException {
      rethrow;
    } on NodeInstallException catch (error) {
      throw PluginSettingsException(
        error.cancelled
            ? PluginSettingsFailure.cancelled
            : PluginSettingsFailure.nodeInstallFailed,
      );
    } on Object {
      throw const PluginSettingsException(
        PluginSettingsFailure.nodeInstallFailed,
      );
    }
  }

  @override
  Future<PluginPackageState> install(
    String version, {
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) => _runPackageOperation(
    (manager, _, guard, onProgress) async {
      await guard.check();
      final status = await manager.install(
        version,
        authorized: true,
        onProgress: onProgress,
        cancel: cancel,
      );
      return _mapStatus(status);
    },
    node: node,
    projectDirectories: projectDirectories,
    allowManagedNodeDownload: allowManagedNodeDownload,
    onProgress: onProgress,
    cancel: cancel,
  );

  @override
  Future<PluginPackageState> update({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) => _runPackageOperation(
    (manager, _, guard, onProgress) async {
      await guard.check();
      final status = await manager.update(
        authorized: true,
        onProgress: onProgress,
        cancel: cancel,
      );
      return _mapStatus(status);
    },
    node: node,
    projectDirectories: projectDirectories,
    allowManagedNodeDownload: allowManagedNodeDownload,
    onProgress: onProgress,
    cancel: cancel,
  );

  @override
  Future<PluginPackageState> rollback({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    Future<void>? cancel,
  }) => _runPackageOperation(
    (manager, _, guard, _) async {
      await guard.check();
      final status = await manager.rollback(authorized: true, cancel: cancel);
      return _mapStatus(status);
    },
    node: node,
    projectDirectories: projectDirectories,
    allowManagedNodeDownload: allowManagedNodeDownload,
    cancel: cancel,
  );

  @override
  Future<PluginPackageState> checkInstalled({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    Future<void>? cancel,
  }) => _runPackageOperation(
    (manager, preflight, guard, _) async {
      await guard.check();
      final status = _mapStatus(await manager.status());
      await guard.check();
      final current = status.current;
      if (current == null) {
        throw const PluginSettingsException(PluginSettingsFailure.notInstalled);
      }
      final directory = await manager.verifiedCurrentDirectory();
      await guard.check();
      if (directory == null) {
        throw const PluginSettingsException(PluginSettingsFailure.notInstalled);
      }
      await preflight(
        PluginPreflightRequest(
          version: current,
          packageDirectory: directory,
          packageName: pluginPackageName,
          entry: pluginPackageEntry,
        ),
      );
      await guard.check();
      return status;
    },
    node: node,
    projectDirectories: projectDirectories,
    allowManagedNodeDownload: allowManagedNodeDownload,
    cancel: cancel,
  );

  @override
  Future<PluginPackageState> setLock(String? version) async {
    try {
      return _mapStatus(
        await _localManager().setLock(version, authorized: true),
      );
    } on PluginPackageException catch (error) {
      throw _mapPackageException(error);
    } on Object {
      throw const PluginSettingsException(PluginSettingsFailure.ioFailed);
    }
  }

  PluginPackageManager _localManager() => PluginPackageManager(
    preflight: (_) async => throw const PluginSettingsException(
      PluginSettingsFailure.preflightFailed,
    ),
  );

  Future<PluginPackageState> _runPackageOperation(
    _PackageAction action, {
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    try {
      return await _withPreflightManager(
        action,
        node: node,
        projectDirectories: projectDirectories,
        allowManagedNodeDownload: allowManagedNodeDownload,
        onProgress: onProgress,
        cancel: cancel,
      );
    } on PluginPackageException catch (error) {
      throw _mapPackageException(error);
    } on PluginSettingsException {
      rethrow;
    } on Object {
      throw const PluginSettingsException(PluginSettingsFailure.unknown);
    }
  }

  Future<PluginPackageState> _withPreflightManager(
    _PackageAction action, {
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    final guard = _CancelGuard(cancel);
    await guard.check();
    if (!isolationSupported) {
      throw const PluginSettingsException(
        PluginSettingsFailure.unsupportedPlatform,
      );
    }
    if (!await isolatorAvailable()) {
      throw const PluginSettingsException(
        PluginSettingsFailure.sandboxUnavailable,
      );
    }
    await guard.check();
    var nodeInstallStarted = false;
    void Function(double progress)? nodeProgress;
    if (onProgress != null) {
      nodeProgress = (value) {
        final progress = value.isFinite ? value.clamp(0.0, 1.0) : 0.0;
        onProgress(progress * _nodePhaseShare);
      };
    }
    final runtime = await _resolveNode(
      node: node,
      projectDirectories: projectDirectories,
      allowManagedDownload: allowManagedNodeDownload,
      onProgress: nodeProgress,
      cancel: cancel,
      guard: guard,
      onManagedInstallStart: () => nodeInstallStarted = true,
    );
    await guard.check();
    final void Function(double progress)? operationProgress = onProgress == null
        ? null
        : (value) {
            final progress = value.isFinite ? value.clamp(0.0, 1.0) : 0.0;
            onProgress(
              nodeInstallStarted
                  ? _nodePhaseShare + progress * (1 - _nodePhaseShare)
                  : progress,
            );
          };
    Directory? temp;
    try {
      try {
        temp = await Directory.systemTemp.createTemp('baocode-plugin-host-');
      } on Object {
        throw const PluginSettingsException(PluginSettingsFailure.ioFailed);
      }
      await guard.check();
      final hostPath = p.join(p.normalize(p.absolute(temp.path)), 'host.mjs');
      try {
        final data = await rootBundle.load(_hostAsset);
        await File(hostPath).writeAsBytes(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
          flush: true,
        );
      } on Object {
        throw const PluginSettingsException(PluginSettingsFailure.ioFailed);
      }
      await guard.check();
      final PluginPackagePreflight preflight;
      if (Platform.isLinux) {
        preflight = LinuxPluginPackagePreflight(
          runtime: runtime,
          hostScriptPath: hostPath,
        ).call;
      } else {
        preflight = PluginPackageCatalogPreflight(
          nodeExecutable: runtime.executable,
          hostScriptPath: hostPath,
          launcher: WindowsPluginSandbox(),
        ).call;
      }
      await guard.check();
      return await action(
        PluginPackageManager(preflight: preflight),
        preflight,
        guard,
        operationProgress,
      );
    } finally {
      if (temp != null) {
        try {
          await temp.delete(recursive: true);
        } on Object {
          // Best effort: only this run's private host copy is removed.
        }
      }
    }
  }

  Future<NodeRuntimeFound> _resolveNode({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedDownload,
    required _CancelGuard guard,
    required void Function() onManagedInstallStart,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    final release = _requireRelease();
    final managed = ManagedNode(release: release);
    var cancelledDuringInstall = false;
    final resolver = NodeRuntimeResolver(
      settings: _nodeSettings(node),
      approvedSha256: {release.executableSha256},
      installed: managed.installed,
      install: () async {
        onManagedInstallStart();
        try {
          await guard.check();
          return await managed.install(onProgress: onProgress, cancel: cancel);
        } on PluginSettingsException {
          cancelledDuringInstall = true;
          rethrow;
        } on NodeInstallException catch (error) {
          if (error.cancelled) cancelledDuringInstall = true;
          rethrow;
        }
      },
      allowDownload:
          allowManagedDownload &&
          (node.mode == NodeMode.auto || node.mode == NodeMode.managed),
      projectDirectories: projectDirectories,
    );
    final resolution = await resolver.resolve();
    await guard.check();
    if (resolution is NodeRuntimeFound) return resolution;
    if (cancelledDuringInstall) {
      throw const PluginSettingsException(PluginSettingsFailure.cancelled);
    }
    throw const PluginSettingsException(PluginSettingsFailure.nodeUnavailable);
  }

  NodeRelease _requireRelease() {
    final release = NodeRelease.forAbi(Abi.current());
    if (release == null ||
        !((Platform.isWindows && release.os == 'windows') ||
            (Platform.isLinux && release.os == 'linux'))) {
      throw const PluginSettingsException(
        PluginSettingsFailure.unsupportedPlatform,
      );
    }
    return release;
  }
}

typedef _PackageAction = Future<PluginPackageState> Function(
  PluginPackageManager manager,
  PluginPackagePreflight preflight,
  _CancelGuard guard,
  void Function(double progress)? onProgress,
);

class _CancelGuard {
  _CancelGuard(Future<void>? signal) {
    if (signal != null) {
      unawaited(
        signal.then<void>((_) {
          _cancelled = true;
        }, onError: (Object _) {}),
      );
    }
  }

  bool _cancelled = false;

  Future<void> check() async {
    await Future<void>.microtask(() {});
    if (_cancelled) {
      throw const PluginSettingsException(PluginSettingsFailure.cancelled);
    }
  }
}

Map<String, Object?> _nodeSettings(NodeRuntimeSettings node) => {
  NodeRuntimeSettings.modeKey: node.mode.name,
  if (node.path != null) NodeRuntimeSettings.pathKey: node.path,
};

PluginPackageState _mapStatus(PluginPackageStatus status) => PluginPackageState(
  current: status.current,
  latestApproved: status.latestApproved,
  locked: status.locked,
  previous: status.previous,
);

PluginSettingsException _mapPackageException(
  PluginPackageException error,
) => PluginSettingsException(switch (error.failure) {
  PluginPackageFailure.cancelled => PluginSettingsFailure.cancelled,
  PluginPackageFailure.downloadFailed => PluginSettingsFailure.downloadFailed,
  PluginPackageFailure.archiveDigestMismatch ||
  PluginPackageFailure.invalidPackage =>
    PluginSettingsFailure.verificationFailed,
  PluginPackageFailure.preflightFailed => PluginSettingsFailure.preflightFailed,
  PluginPackageFailure.locked => PluginSettingsFailure.locked,
  PluginPackageFailure.noPrevious => PluginSettingsFailure.noPrevious,
  PluginPackageFailure.notAuthorized ||
  PluginPackageFailure.invalidVersion ||
  PluginPackageFailure.unsafePath ||
  PluginPackageFailure.invalidState ||
  PluginPackageFailure.extractionFailed ||
  PluginPackageFailure.ioFailed => PluginSettingsFailure.ioFailed,
});

PluginNodeSource _mapSource(NodeRuntimeSource source) => switch (source) {
  NodeRuntimeSource.preferred => PluginNodeSource.preferred,
  NodeRuntimeSource.custom => PluginNodeSource.custom,
  NodeRuntimeSource.system => PluginNodeSource.system,
  NodeRuntimeSource.managed => PluginNodeSource.managed,
  NodeRuntimeSource.downloaded => PluginNodeSource.downloaded,
};

PluginNodeIssueKind _mapIssue(NodeFailureKind kind) => switch (kind) {
  NodeFailureKind.notFound => PluginNodeIssueKind.notFound,
  NodeFailureKind.rejected => PluginNodeIssueKind.rejected,
  NodeFailureKind.untrusted => PluginNodeIssueKind.untrusted,
  NodeFailureKind.probeFailed => PluginNodeIssueKind.probeFailed,
  NodeFailureKind.incompatible => PluginNodeIssueKind.incompatible,
  NodeFailureKind.changed => PluginNodeIssueKind.changed,
  NodeFailureKind.needsDownload => PluginNodeIssueKind.needsDownload,
  NodeFailureKind.managedFailed => PluginNodeIssueKind.managedFailed,
  NodeFailureKind.installFailed => PluginNodeIssueKind.installFailed,
};
