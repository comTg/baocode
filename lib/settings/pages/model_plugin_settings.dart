import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../ide/ide_button.dart';
import '../../ide/ide_dialog.dart';
import '../../ide/ide_menu.dart';
import '../../l10n/l10n.dart';
import '../../models/plugins/plugin_settings.dart';
import '../../models/plugins/plugin_settings_stub.dart'
    if (dart.library.io) '../../models/plugins/plugin_settings_io.dart'
    as plugin_service;
import '../../platform/app_platform.dart';
import '../user_settings.dart';
import '../../theme/workbench_theme.dart' show themeColors;
import 'settings_dropdown.dart';
import 'settings_widgets.dart';

/// Settings → Models → Community Model Plugin: a folded, desktop-only entry
/// that manages the one approved Qoder / Qoder CN plugin. Opening it reads
/// local state only; none of the choices download or execute anything until
/// the user confirms the specific action.
class ModelPluginSettingsSection extends StatefulWidget {
  const ModelPluginSettingsSection({
    super.key,
    required this.open,
    required this.onToggle,
    this.service,
    this.projectDirectories = const [],
  });

  final bool open;
  final VoidCallback onToggle;
  final PluginSettingsService? service;
  final List<String> projectDirectories;

  @override
  State<ModelPluginSettingsSection> createState() =>
      _ModelPluginSettingsSectionState();
}

class _ModelPluginSettingsSectionState
    extends State<ModelPluginSettingsSection> {
  bool _initialized = false;
  bool _mac = false;
  bool _serviceSupported = true;
  PluginSettingsService? _service;

  late NodeMode _nodeMode = NodeMode.auto;
  String? _nodePath;
  bool _savingNodeMode = false;
  bool _savingPath = false;
  bool _pathSaveFailed = false;
  bool _startingAction = false;
  Future<void>? _pendingPathSave;
  PluginNodeCheck? _nodeCheck;
  bool _checkingNode = false;
  int _nodeEpoch = 0;
  _NodeNotice? _nodeNotice;

  bool? _isolatorAvailable;
  PluginPackageState? _status;
  bool _loadingStatus = true;
  PluginSettingsFailure? _statusFailure;

  _Operation? _busy;
  double? _progress;
  Completer<void>? _cancel;
  bool _preparingAction = false;
  PluginSettingsFailure? _operationFailure;
  _OperationNotice? _operationNotice;

  bool get _operationBusy => _busy != null || _preparingAction;
  bool get _blocked => _operationBusy || _savingNodeMode || _savingPath;
  bool get _canEditNode => !_operationBusy && !_savingNodeMode;
  bool get _canStartAction =>
      !_operationBusy && !_checkingNode && !_savingNodeMode;
  bool get _canToggleLock => !_operationBusy && !_savingNodeMode;

  @override
  void initState() {
    super.initState();
    if (widget.open) _openSettings();
  }

  @override
  void didUpdateWidget(covariant ModelPluginSettingsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.open && !oldWidget.open && !_initialized) _openSettings();
  }

  @override
  void dispose() {
    final cancel = _cancel;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
    super.dispose();
  }

  void _openSettings() {
    _initialized = true;
    final preference = NodeRuntimeSettings.fromMap(
      SettingsFiles.instance.settings.values,
    );
    _nodeMode = preference.mode;
    _nodePath = preference.path;
    if (AppPlatform.isMacOS) {
      _mac = true;
      _loadingStatus = false;
      return;
    }
    final service = _service =
        widget.service ?? plugin_service.createModelPluginSettingsService();
    if (!service.isolationSupported) {
      _serviceSupported = false;
      _loadingStatus = false;
      return;
    }
    unawaited(_loadState());
  }

  Future<void> _loadState() async {
    final service = _service;
    if (service == null) return;
    try {
      final available = await service.isolatorAvailable();
      if (!mounted) return;
      setState(() => _isolatorAvailable = available);
      final status = await service.status();
      if (!mounted) return;
      setState(() {
        _status = status;
        _loadingStatus = false;
        _statusFailure = null;
      });
    } on PluginSettingsException catch (error) {
      if (!mounted) return;
      setState(() {
        _loadingStatus = false;
        _statusFailure = error.failure;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loadingStatus = false;
        _statusFailure = PluginSettingsFailure.unknown;
      });
    }
  }

  Future<void> _reloadStatus() async {
    if (_blocked || _loadingStatus) return;
    setState(() {
      _loadingStatus = true;
      _statusFailure = null;
    });
    await _loadState();
  }

  void _invalidateNodeCheck() {
    _nodeEpoch++;
    _checkingNode = false;
    _nodeCheck = null;
  }

  Future<void> _setNodeMode(NodeMode mode) async {
    if (_operationBusy || _savingNodeMode) return;
    await _settleNodePath();
    if (!mounted || _operationBusy || _savingNodeMode || mode == _nodeMode) {
      return;
    }
    if (_pathSaveFailed) return;
    final previous = _nodeMode;
    setState(() {
      _savingNodeMode = true;
      _nodeMode = mode;
      _nodeNotice = null;
      _operationFailure = null;
      _operationNotice = null;
      _invalidateNodeCheck();
    });
    try {
      await SettingsFiles.instance.settings.update(
        NodeRuntimeSettings.modeKey,
        mode.name,
      );
      if (!mounted) return;
      setState(() {
        _savingNodeMode = false;
        _pathSaveFailed = false;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _nodeMode = previous;
        _savingNodeMode = false;
        _nodeNotice = _NodeNotice.saveFailed;
      });
    }
  }

  Future<void> _submitNodePath(String raw) async {
    if (_blocked) return;
    final value = raw.trim();
    if (_nodeMode == NodeMode.custom && value.isEmpty) {
      setState(() {
        _nodeNotice = _NodeNotice.pathRequired;
        _pathSaveFailed = false;
        _operationFailure = null;
        _operationNotice = null;
        _invalidateNodeCheck();
      });
      return;
    }
    await _setNodePath(value.isEmpty ? null : value);
  }

  Future<void> _setNodePath(String? next) {
    if (_operationBusy || _savingNodeMode || _savingPath) {
      return _pendingPathSave ?? Future<void>.value();
    }
    if (next == _nodePath) return Future<void>.value();
    final previous = _nodePath;
    setState(() {
      _savingPath = true;
      _nodePath = next;
      _nodeNotice = null;
      _pathSaveFailed = false;
      _operationFailure = null;
      _operationNotice = null;
      _invalidateNodeCheck();
    });
    late final Future<void> save;
    save = _persistNodePath(previous, next).whenComplete(() {
      if (identical(_pendingPathSave, save)) _pendingPathSave = null;
    });
    _pendingPathSave = save;
    return save;
  }

  Future<void> _persistNodePath(String? previous, String? next) async {
    try {
      await SettingsFiles.instance.settings.update(
        NodeRuntimeSettings.pathKey,
        next,
      );
      if (!mounted) return;
      setState(() => _savingPath = false);
    } on Object {
      if (!mounted) return;
      setState(() {
        _nodePath = previous;
        _savingPath = false;
        _pathSaveFailed = true;
        _nodeNotice = _NodeNotice.saveFailed;
      });
    }
  }

  Future<void> _settleNodePath() async {
    FocusManager.instance.primaryFocus?.unfocus();
    FocusManager.instance.applyFocusChangesIfNeeded();
    final pending = _pendingPathSave;
    if (pending != null) await pending;
  }

  Future<bool> _commitNodePath() async {
    await _settleNodePath();
    if (!mounted) return false;
    if (_nodeNotice == _NodeNotice.pathRequired ||
        _pathSaveFailed ||
        _savingPath) {
      return false;
    }
    return true;
  }

  Future<bool> _beginAction({
    bool requireValidPath = true,
    bool allowCheckingNode = false,
  }) async {
    if (_startingAction ||
        _operationBusy ||
        _savingNodeMode ||
        (!allowCheckingNode && _checkingNode)) {
      return false;
    }
    _startingAction = true;
    try {
      if (requireValidPath) {
        if (!await _commitNodePath()) return false;
      } else {
        await _settleNodePath();
      }
      if (!mounted) return false;
      if (_operationBusy ||
          _savingNodeMode ||
          (!allowCheckingNode && _checkingNode)) {
        return false;
      }
      return true;
    } finally {
      _startingAction = false;
    }
  }

  Future<void> _clearNodePath() async {
    if (_operationBusy || _savingNodeMode) return;
    await _settleNodePath();
    if (!mounted || _operationBusy || _savingNodeMode) return;
    if (_nodePath == null) {
      if (_nodeNotice != null || _pathSaveFailed) {
        setState(() {
          _nodeNotice = null;
          _pathSaveFailed = false;
        });
      }
      return;
    }
    await _setNodePath(null);
  }

  Future<void> _detectNode() async {
    if (!_canStartAction) return;
    if (!await _beginAction()) return;
    if (!mounted) return;
    final service = _service;
    if (service == null) return;
    final epoch = ++_nodeEpoch;
    final node = NodeRuntimeSettings(mode: _nodeMode, path: _nodePath);
    setState(() {
      _checkingNode = true;
      _nodeCheck = null;
      _nodeNotice = null;
      _operationFailure = null;
      _operationNotice = null;
    });
    PluginNodeCheck check;
    try {
      check = await service.checkNode(
        node: node,
        projectDirectories: widget.projectDirectories,
      );
    } on Object {
      check = const PluginNodeCheck.unavailable(
        issues: [PluginNodeIssue(PluginNodeIssueKind.probeFailed)],
      );
    }
    if (!mounted || epoch != _nodeEpoch) return;
    setState(() {
      _checkingNode = false;
      _nodeCheck = check;
    });
  }

  Future<bool> _confirm({
    required String title,
    required String detail,
    required String actionLabel,
  }) async {
    final result = await showIdeDialog(
      context,
      message: title,
      detail: detail,
      buttons: [actionLabel],
      type: IdeDialogType.warning,
    );
    return result == 0;
  }

  Future<void> _prepareManagedNode() async {
    if (!_canStartAction) return;
    if (!await _beginAction()) return;
    if (!mounted) return;
    final l10n = context.l10n;
    final confirmed = await _confirm(
      title: l10n.modelPluginConfirmPrepareNodeTitle(
        supportedPluginNodeVersion,
      ),
      detail: l10n.modelPluginConfirmPrepareNodeDetail(
        supportedPluginNodeVersion,
      ),
      actionLabel: l10n.modelPluginConfirmPrepareNodeAction,
    );
    if (!confirmed ||
        !mounted ||
        _operationBusy ||
        _checkingNode ||
        _savingNodeMode) {
      return;
    }
    final service = _service;
    if (service == null) return;
    await _runOperation(
      kind: _Operation.prepareNode,
      action: (onProgress, cancel) async {
        await service.prepareManagedNode(
          onProgress: onProgress,
          cancel: cancel,
        );
        return null;
      },
      noticeOnSuccess: _OperationNotice.nodePrepared,
      invalidateNodeCheck: true,
    );
  }

  Future<void> _runPreflightAction(_PluginAction action) async {
    if (!_canStartAction) return;
    if (!await _beginAction()) return;
    if (!mounted) return;
    final status = _status;
    final service = _service;
    if (status == null || service == null) return;
    final l10n = context.l10n;
    if (_isolatorAvailable != true) {
      setState(
        () => _operationFailure = PluginSettingsFailure.sandboxUnavailable,
      );
      return;
    }
    final targetVersion = switch (action) {
      _PluginAction.install || _PluginAction.update => status.latestApproved,
      _PluginAction.checkInstalled => status.current,
      _PluginAction.rollback => status.previous,
    };
    if (targetVersion == null) return;
    if ((action == _PluginAction.update || action == _PluginAction.rollback) &&
        status.isLocked) {
      setState(() => _operationFailure = PluginSettingsFailure.locked);
      return;
    }
    final node = NodeRuntimeSettings(mode: _nodeMode, path: _nodePath);
    setState(() {
      _preparingAction = true;
      _operationFailure = null;
      _operationNotice = null;
    });
    final PluginNodeCheck check;
    try {
      check = await service.checkNode(
        node: node,
        projectDirectories: widget.projectDirectories,
      );
    } on PluginSettingsException catch (error) {
      if (!mounted) return;
      setState(() {
        _preparingAction = false;
        _operationFailure = error.failure;
      });
      return;
    } on Object {
      if (!mounted) return;
      setState(() {
        _preparingAction = false;
        _operationFailure = PluginSettingsFailure.unknown;
      });
      return;
    }
    if (!mounted) return;
    final canPrepareNode =
        !check.available &&
        check.needsInstall &&
        (node.mode == NodeMode.auto || node.mode == NodeMode.managed);
    setState(() {
      _preparingAction = false;
      _nodeEpoch++;
      _checkingNode = false;
      _nodeCheck = check;
    });
    if (!check.available && !canPrepareNode) {
      setState(() => _operationFailure = PluginSettingsFailure.nodeUnavailable);
      return;
    }
    final allowNodeDownload = !check.available && canPrepareNode;
    final downloadsPlugin =
        action == _PluginAction.install || action == _PluginAction.update;
    final title = switch (action) {
      _PluginAction.install => l10n.modelPluginConfirmInstallTitle,
      _PluginAction.checkInstalled => l10n.modelPluginConfirmCheckTitle,
      _PluginAction.update => l10n.modelPluginConfirmUpdateTitle,
      _PluginAction.rollback => l10n.modelPluginConfirmRollbackTitle,
    };
    final actionLabel = switch (action) {
      _PluginAction.install => l10n.modelPluginConfirmInstallAction,
      _PluginAction.checkInstalled => l10n.modelPluginConfirmCheckAction,
      _PluginAction.update => l10n.modelPluginConfirmUpdateAction,
      _PluginAction.rollback => l10n.modelPluginConfirmRollbackAction,
    };
    final detail = [
      l10n.modelPluginConfirmPackage(
        communityModelPluginPackageName,
        targetVersion,
      ),
      l10n.modelPluginConfirmSandbox,
      if (downloadsPlugin && allowNodeDownload)
        l10n.modelPluginConfirmDownloadBoth(supportedPluginNodeVersion)
      else if (downloadsPlugin)
        l10n.modelPluginConfirmDownloadPlugin
      else if (allowNodeDownload)
        l10n.modelPluginConfirmDownloadNode(supportedPluginNodeVersion)
      else
        l10n.modelPluginConfirmNoDownload,
      l10n.modelPluginConfirmNoAuth,
    ].join('\n');
    final confirmed = await _confirm(
      title: title,
      detail: detail,
      actionLabel: actionLabel,
    );
    if (!confirmed ||
        !mounted ||
        _operationBusy ||
        _checkingNode ||
        _savingNodeMode) {
      return;
    }
    await _runOperation(
      kind: switch (action) {
        _PluginAction.install => _Operation.install,
        _PluginAction.checkInstalled => _Operation.checkInstalled,
        _PluginAction.update => _Operation.update,
        _PluginAction.rollback => _Operation.rollback,
      },
      action: (onProgress, cancel) => switch (action) {
        _PluginAction.install => service.install(
          targetVersion,
          node: node,
          projectDirectories: widget.projectDirectories,
          allowManagedNodeDownload: allowNodeDownload,
          onProgress: onProgress,
          cancel: cancel,
        ),
        _PluginAction.update => service.update(
          node: node,
          projectDirectories: widget.projectDirectories,
          allowManagedNodeDownload: allowNodeDownload,
          onProgress: onProgress,
          cancel: cancel,
        ),
        _PluginAction.checkInstalled => service.checkInstalled(
          node: node,
          projectDirectories: widget.projectDirectories,
          allowManagedNodeDownload: allowNodeDownload,
          cancel: cancel,
        ),
        _PluginAction.rollback => service.rollback(
          node: node,
          projectDirectories: widget.projectDirectories,
          allowManagedNodeDownload: allowNodeDownload,
          cancel: cancel,
        ),
      },
      noticeOnSuccess: _OperationNotice.preflightPassed,
      invalidateNodeCheck: allowNodeDownload,
    );
  }

  Future<void> _toggleLock(bool lock) async {
    if (!_canToggleLock) return;
    if (!await _beginAction(requireValidPath: false, allowCheckingNode: true)) {
      return;
    }
    if (!mounted) return;
    final status = _status;
    final service = _service;
    if (status == null || service == null) return;
    if (lock && status.current == null) return;
    if (!lock && !status.isLocked) return;
    final l10n = context.l10n;
    final version = lock ? status.current! : (status.locked ?? status.current!);
    final detail = [
      l10n.modelPluginConfirmPackage(communityModelPluginPackageName, version),
      lock
          ? l10n.modelPluginConfirmLockDetail
          : l10n.modelPluginConfirmUnlockDetail,
    ].join('\n');
    final confirmed = await _confirm(
      title: lock
          ? l10n.modelPluginConfirmLockTitle
          : l10n.modelPluginConfirmUnlockTitle,
      detail: detail,
      actionLabel: lock
          ? l10n.modelPluginConfirmLockAction
          : l10n.modelPluginConfirmUnlockAction,
    );
    if (!confirmed ||
        !mounted ||
        _operationBusy ||
        _checkingNode ||
        _savingNodeMode) {
      return;
    }
    await _runOperation(
      kind: lock ? _Operation.lock : _Operation.unlock,
      action: (_, _) => service.setLock(lock ? status.current : null),
    );
  }

  Future<void> _runOperation({
    required _Operation kind,
    required Future<PluginPackageState?> Function(
      void Function(double progress) onProgress,
      Future<void>? cancel,
    )
    action,
    _OperationNotice? noticeOnSuccess,
    bool invalidateNodeCheck = false,
  }) async {
    if (_busy != null || _preparingAction) return;
    final cancel = Completer<void>();
    setState(() {
      _busy = kind;
      _progress = null;
      _cancel = cancel;
      _operationFailure = null;
      _operationNotice = null;
    });
    void onProgress(double value) {
      if (!mounted || _busy != kind) return;
      final next = value.clamp(0.0, 1.0).toDouble();
      final previous = _progress;
      if (previous != null && next < previous) return;
      setState(() => _progress = next);
    }

    try {
      final state = await action(
        onProgress,
        _canCancel(kind) ? cancel.future : null,
      );
      if (!mounted) return;
      final cancelled = _canCancel(kind) && cancel.isCompleted;
      setState(() {
        _busy = null;
        _progress = null;
        _cancel = null;
        if (state != null) _status = state;
        if (invalidateNodeCheck) _invalidateNodeCheck();
        if (cancelled) {
          _operationNotice = _OperationNotice.cancelled;
        } else if (noticeOnSuccess != null) {
          _operationNotice = noticeOnSuccess;
        }
      });
    } on PluginSettingsException catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = null;
        _progress = null;
        _cancel = null;
        if (invalidateNodeCheck) _invalidateNodeCheck();
        if (error.cancelled) {
          _operationNotice = _OperationNotice.cancelled;
        } else {
          _operationFailure = error.failure;
        }
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _busy = null;
        _progress = null;
        _cancel = null;
        if (invalidateNodeCheck) _invalidateNodeCheck();
        _operationFailure = PluginSettingsFailure.unknown;
      });
    }
  }

  void _cancelOperation() {
    final cancel = _cancel;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return SettingsFolding(
      title: l10n.modelPluginTitle,
      description: l10n.modelPluginDescription,
      summary: l10n.modelPluginSummary,
      open: widget.open,
      onToggle: widget.onToggle,
      children: widget.open ? _buildRows(l10n) : const [],
    );
  }

  List<Widget> _buildRows(AppLocalizations l10n) {
    if (_mac) {
      return [
        SettingsRow(
          label: l10n.modelPluginPackageDisplayName,
          description: l10n.modelPluginMacUnsupported,
        ),
      ];
    }
    if (!_serviceSupported) {
      return [
        SettingsRow(
          label: l10n.modelPluginPackageDisplayName,
          description: l10n.modelPluginErrorUnsupported,
        ),
      ];
    }
    final rows = <Widget>[];
    if (_isolatorAvailable == false) {
      rows.add(
        SettingsRow(
          label: l10n.modelPluginSandboxTitle,
          below: [
            Text(
              AppPlatform.isLinux
                  ? l10n.modelPluginSandboxUnavailableLinux
                  : l10n.modelPluginSandboxUnavailable,
              style: _errorStyle,
            ),
          ],
        ),
      );
    }
    final operation = _operationRow(l10n);
    if (operation != null) rows.add(operation);
    rows.addAll(_statusRows(l10n));
    rows.addAll(_nodeRows(l10n));
    return rows;
  }

  TextStyle get _errorStyle =>
      SettingsText.description.copyWith(color: themeColors['errorForeground']);

  Widget _rowTrailing(Widget child) => ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 360),
    child: child,
  );

  Widget? _operationRow(AppLocalizations l10n) {
    final busy = _busy;
    final content = <Widget>[
      if (_preparingAction)
        Text(l10n.modelPluginNodeDetecting, style: SettingsText.description),
      if (busy != null) ...[
        Text(_operationLabel(l10n, busy), style: SettingsText.description),
        if (_reportsProgress(busy) || _progress != null) ...[
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: _progress ?? 0,
              minHeight: 2,
              color: themeColors['progressBar.background'],
              backgroundColor: Colors.transparent,
            ),
          ),
        ],
      ],
      if (_operationFailure != null)
        Text(_failureLabel(l10n, _operationFailure!), style: _errorStyle),
      if (_operationNotice != null)
        Text(
          _noticeLabel(l10n, _operationNotice!),
          style: SettingsText.description,
        ),
    ];
    if (content.isEmpty) return null;
    return SettingsRow(
      label: l10n.modelPluginStatusTitle,
      below: content,
      trailing: busy != null && _canCancel(busy)
          ? _rowTrailing(
              IdeButton(
                label: l10n.commonCancel,
                secondary: true,
                onPressed: _cancelOperation,
              ),
            )
          : null,
    );
  }

  List<Widget> _statusRows(AppLocalizations l10n) {
    if (_loadingStatus) {
      return [
        SettingsRow(
          label: l10n.modelPluginPackageDisplayName,
          description: l10n.modelPluginStatusLoading,
        ),
      ];
    }
    if (_statusFailure != null) {
      return [
        SettingsRow(
          label: l10n.modelPluginPackageDisplayName,
          description: l10n.modelPluginStatusLoadFailed,
          trailing: _rowTrailing(
            IdeButton(
              label: l10n.modelsRetry,
              secondary: true,
              onPressed: _blocked ? null : () => unawaited(_reloadStatus()),
            ),
          ),
        ),
      ];
    }
    final status = _status;
    if (status == null) return const [];
    final canAct = _isolatorAvailable == true && _canStartAction;
    if (!status.installed) {
      return [
        SettingsRow(
          label: l10n.modelPluginPackageDisplayName,
          description: l10n.modelPluginNotInstalled,
          trailing: _rowTrailing(
            IdeButton(
              label: l10n.modelPluginInstall(status.latestApproved),
              onPressed: canAct
                  ? () => unawaited(_runPreflightAction(_PluginAction.install))
                  : null,
            ),
          ),
        ),
      ];
    }
    return [
      SettingsRow(
        label: l10n.modelPluginCurrent,
        description: status.current!,
        trailing: _rowTrailing(
          IdeButton(
            label: l10n.modelPluginCheck,
            secondary: true,
            onPressed: canAct
                ? () => unawaited(
                    _runPreflightAction(_PluginAction.checkInstalled),
                  )
                : null,
          ),
        ),
      ),
      if (status.updateAvailable)
        SettingsRow(
          label: l10n.modelPluginLatestApproved,
          description: status.latestApproved,
          trailing: _rowTrailing(
            IdeButton(
              label: l10n.modelPluginUpdate(status.latestApproved),
              onPressed: canAct && !status.isLocked
                  ? () => unawaited(_runPreflightAction(_PluginAction.update))
                  : null,
            ),
          ),
        ),
      if (status.canRollback && status.previous != status.latestApproved)
        SettingsRow(
          label: l10n.modelPluginPrevious,
          description: status.previous!,
          trailing: _rowTrailing(
            IdeButton(
              label: l10n.modelPluginRollback(status.previous!),
              secondary: true,
              onPressed: canAct && !status.isLocked
                  ? () => unawaited(_runPreflightAction(_PluginAction.rollback))
                  : null,
            ),
          ),
        ),
      SettingsRow(
        label: l10n.modelPluginLockTitle,
        description: status.isLocked
            ? l10n.modelPluginLockedTo(status.locked!)
            : l10n.modelPluginLockUnlocked,
        trailing: _rowTrailing(_lockButton(l10n, status)),
      ),
    ];
  }

  Widget _lockButton(AppLocalizations l10n, PluginPackageState status) {
    final enabled = _canToggleLock;
    if (status.isLocked) {
      return IdeButton(
        label: l10n.modelPluginUnlock,
        secondary: true,
        onPressed: enabled ? () => unawaited(_toggleLock(false)) : null,
      );
    }
    return IdeButton(
      label: l10n.modelPluginLock,
      onPressed: enabled ? () => unawaited(_toggleLock(true)) : null,
    );
  }

  List<Widget> _nodeRows(AppLocalizations l10n) {
    final editable = _canEditNode;
    final actionable = _canStartAction;
    final rows = <Widget>[
      SettingsRow(
        label: l10n.modelPluginNodeTitle,
        description: l10n.modelPluginNodePolicy(supportedPluginNodeVersion),
        trailing: _rowTrailing(
          SettingsDropdown(
            current: _nodeModeLabel(l10n, _nodeMode),
            semanticLabel: l10n.modelsChoiceLabel(
              l10n.modelPluginNodeMode,
              _nodeModeLabel(l10n, _nodeMode),
            ),
            entries: () => [
              for (final mode in NodeMode.values)
                IdeMenuAction(
                  _nodeModeLabel(l10n, mode),
                  checked: _nodeMode == mode,
                  enabled: editable,
                  onSelected: () => unawaited(_setNodeMode(mode)),
                ),
            ],
          ),
        ),
      ),
    ];
    if (_nodeMode == NodeMode.auto || _nodeMode == NodeMode.custom) {
      final auto = _nodeMode == NodeMode.auto;
      rows.add(
        SettingsRow(
          label: auto
              ? l10n.modelPluginNodeAutoPath
              : l10n.modelPluginNodeCustomPath,
          description: l10n.modelPluginNodePathHint,
          trailing: _rowTrailing(
            Wrap(
              spacing: 6,
              runSpacing: 6,
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                _pathField(l10n, auto),
                if (auto && _nodePath != null)
                  IdeButton(
                    label: l10n.modelPluginNodeClearPath,
                    secondary: true,
                    onPressed: editable
                        ? () => unawaited(_clearNodePath())
                        : null,
                  ),
              ],
            ),
          ),
        ),
      );
    }
    rows.add(
      SettingsRow(
        label: l10n.modelPluginNodeResultTitle,
        below: [
          if (_nodeNotice != null)
            Text(_nodeNoticeLabel(l10n, _nodeNotice!), style: _errorStyle),
          if (_checkingNode)
            Text(l10n.modelPluginNodeDetecting, style: SettingsText.description)
          else if (_nodeCheck != null)
            _nodeCheckWidget(l10n, _nodeCheck!),
        ],
        trailing: _rowTrailing(
          Wrap(
            spacing: 6,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              IdeButton(
                label: l10n.modelPluginNodeDetect,
                secondary: true,
                spinning: _checkingNode,
                onPressed: actionable ? () => unawaited(_detectNode()) : null,
              ),
              if (_nodeMode == NodeMode.managed)
                IdeButton(
                  label: l10n.modelPluginPrepareNode,
                  onPressed: actionable
                      ? () => unawaited(_prepareManagedNode())
                      : null,
                ),
            ],
          ),
        ),
      ),
    );
    return rows;
  }

  Widget _pathField(AppLocalizations l10n, bool auto) {
    final label = auto
        ? l10n.modelPluginNodeAutoPath
        : l10n.modelPluginNodeCustomPath;
    final interactive = !_blocked;
    return Opacity(
      key: const ValueKey('model-plugin-node-path-field'),
      opacity: interactive ? 1 : 0.6,
      child: AbsorbPointer(
        absorbing: !interactive,
        child: ExcludeFocus(
          excluding: !interactive,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final width = constraints.maxWidth.isFinite
                  ? math.min(220.0, constraints.maxWidth)
                  : 220.0;
              return SizedBox(
                width: width,
                child: SettingsTextField(
                  key: ValueKey(
                    'model-plugin-node-path-${_nodeMode.name}-${_nodePath ?? ''}',
                  ),
                  value: _nodePath ?? '',
                  width: width,
                  semanticLabel: label,
                  onSubmitted: (value) => unawaited(_submitNodePath(value)),
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _nodeCheckWidget(AppLocalizations l10n, PluginNodeCheck check) {
    if (check.available) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.modelPluginNodeFoundTitle, style: SettingsText.description),
          const SizedBox(height: 2),
          Text(
            l10n.modelPluginNodeSource(_sourceLabel(l10n, check.source!)),
            style: SettingsText.description,
          ),
          Text(
            l10n.modelPluginNodeVersion(check.version!),
            style: SettingsText.description,
          ),
          Text(
            l10n.modelPluginNodePath(check.executable!),
            style: SettingsText.path,
          ),
        ],
      );
    }
    final issues = <Widget>[];
    final seen = <PluginNodeIssueKind>{};
    for (final issue in check.issues) {
      if (!seen.add(issue.kind)) continue;
      issues.add(
        Text(
          '• ${_nodeIssueLabel(l10n, issue.kind)}',
          style: SettingsText.description,
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.modelPluginNodeUnavailable(supportedPluginNodeVersion),
          style: SettingsText.description,
        ),
        ...issues,
      ],
    );
  }
}

enum _PluginAction { install, checkInstalled, update, rollback }

enum _Operation {
  prepareNode,
  checkInstalled,
  install,
  update,
  rollback,
  lock,
  unlock,
}

enum _OperationNotice { preflightPassed, cancelled, nodePrepared }

enum _NodeNotice { pathRequired, saveFailed }

bool _canCancel(_Operation operation) => switch (operation) {
  _Operation.prepareNode ||
  _Operation.checkInstalled ||
  _Operation.install ||
  _Operation.update ||
  _Operation.rollback => true,
  _Operation.lock || _Operation.unlock => false,
};

bool _reportsProgress(_Operation operation) => switch (operation) {
  _Operation.prepareNode || _Operation.install || _Operation.update => true,
  _Operation.checkInstalled ||
  _Operation.rollback ||
  _Operation.lock ||
  _Operation.unlock => false,
};

String _operationLabel(AppLocalizations l10n, _Operation operation) =>
    switch (operation) {
      _Operation.prepareNode => l10n.modelPluginBusyNode,
      _Operation.checkInstalled => l10n.modelPluginBusyCheck,
      _Operation.install => l10n.modelPluginBusyInstall,
      _Operation.update => l10n.modelPluginBusyUpdate,
      _Operation.rollback => l10n.modelPluginBusyRollback,
      _Operation.lock || _Operation.unlock => l10n.modelPluginBusyLock,
    };

String _noticeLabel(AppLocalizations l10n, _OperationNotice notice) =>
    switch (notice) {
      _OperationNotice.preflightPassed => l10n.modelPluginPreflightPassed,
      _OperationNotice.cancelled => l10n.modelPluginCancelled,
      _OperationNotice.nodePrepared => l10n.modelPluginNodePrepared,
    };

String _failureLabel(
  AppLocalizations l10n,
  PluginSettingsFailure failure,
) => switch (failure) {
  PluginSettingsFailure.unsupportedPlatform => l10n.modelPluginErrorUnsupported,
  PluginSettingsFailure.sandboxUnavailable => l10n.modelPluginErrorSandbox,
  PluginSettingsFailure.nodeUnavailable => l10n.modelPluginErrorNode(
    supportedPluginNodeVersion,
  ),
  PluginSettingsFailure.nodeInstallFailed => l10n.modelPluginErrorNodeInstall,
  PluginSettingsFailure.notInstalled => l10n.modelPluginErrorNotInstalled,
  PluginSettingsFailure.cancelled => l10n.modelPluginCancelled,
  PluginSettingsFailure.downloadFailed => l10n.modelPluginErrorDownload,
  PluginSettingsFailure.verificationFailed => l10n.modelPluginErrorVerification,
  PluginSettingsFailure.preflightFailed => l10n.modelPluginErrorPreflight,
  PluginSettingsFailure.locked => l10n.modelPluginErrorLocked,
  PluginSettingsFailure.noPrevious => l10n.modelPluginErrorNoPrevious,
  PluginSettingsFailure.ioFailed => l10n.modelPluginErrorIo,
  PluginSettingsFailure.unknown => l10n.modelPluginErrorUnknown,
};

String _nodeModeLabel(AppLocalizations l10n, NodeMode mode) => switch (mode) {
  NodeMode.auto => l10n.modelPluginNodeModeAuto,
  NodeMode.system => l10n.modelPluginNodeModeSystem,
  NodeMode.managed => l10n.modelPluginNodeModeManaged,
  NodeMode.custom => l10n.modelPluginNodeModeCustom,
};

String _sourceLabel(AppLocalizations l10n, PluginNodeSource source) =>
    switch (source) {
      PluginNodeSource.preferred => l10n.modelPluginSourcePreferred,
      PluginNodeSource.custom => l10n.modelPluginSourceCustom,
      PluginNodeSource.system => l10n.modelPluginSourceSystem,
      PluginNodeSource.managed => l10n.modelPluginSourceManaged,
      PluginNodeSource.downloaded => l10n.modelPluginSourceDownloaded,
    };

String _nodeNoticeLabel(AppLocalizations l10n, _NodeNotice notice) =>
    switch (notice) {
      _NodeNotice.pathRequired => l10n.modelPluginNodeCustomRequired,
      _NodeNotice.saveFailed => l10n.modelPluginNodeSaveFailed,
    };

String _nodeIssueLabel(
  AppLocalizations l10n,
  PluginNodeIssueKind issue,
) => switch (issue) {
  PluginNodeIssueKind.notFound => l10n.modelPluginNodeIssueNotFound,
  PluginNodeIssueKind.rejected => l10n.modelPluginNodeIssueRejected,
  PluginNodeIssueKind.untrusted => l10n.modelPluginNodeIssueUntrusted,
  PluginNodeIssueKind.probeFailed => l10n.modelPluginNodeIssueProbeFailed,
  PluginNodeIssueKind.incompatible => l10n.modelPluginNodeIssueIncompatible(
    supportedPluginNodeVersion,
  ),
  PluginNodeIssueKind.changed => l10n.modelPluginNodeIssueChanged,
  PluginNodeIssueKind.needsDownload => l10n.modelPluginNodeIssueNeedsDownload(
    supportedPluginNodeVersion,
  ),
  PluginNodeIssueKind.managedFailed => l10n.modelPluginNodeIssueManagedFailed,
  PluginNodeIssueKind.installFailed => l10n.modelPluginNodeIssueInstallFailed,
};
