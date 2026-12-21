import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../ide/ide_button.dart';
import '../../ide/ide_dialog.dart';
import '../../ide/ide_hover.dart';
import '../../ide/ide_input.dart';
import '../../l10n/l10n.dart';
import '../../models/plugins/model_plugin_transport.dart' show ModelPluginSite;
import '../../models/plugins/node_runtime.dart';
import '../../models/plugins/plugin_account_vault.dart';
import '../../models/plugins/plugin_accounts.dart';
import '../../models/plugins/plugin_catalog.dart';
import '../../models/plugins/plugin_desktop_login.dart';
import '../../models/plugins/qoder_pat_bridge.dart';
import '../../theme/codicons.dart';
import '../../theme/workbench_theme.dart' show themeColors;

/// Local UI for a single installed release. Site approval is checked by the
/// adapter before either dialog opens. No credential is returned to settings.
class QoderPatDialogs {
  const QoderPatDialogs(this.context, this.release);

  final BuildContext context;
  final PluginPackageRelease release;

  Future<bool> confirm(ModelPluginSite site, Future<void> cancelled) async {
    if (site != ModelPluginSite.qoder || !context.mounted) return false;
    return confirmQoderPatLogin(
      context,
      version: release.version,
      cancelled: cancelled,
    );
  }

  Future<String?> prompt(Future<void> cancelled) async {
    if (!context.mounted) return null;
    final value = await promptQoderPat(context, cancelled);
    return context.mounted ? value : null;
  }

  Future<PluginAccountSnapshot> signIn({
    required PluginAccountVault vault,
    required NodeRuntimeFound runtime,
    required String packageDirectory,
  }) async {
    const site = ModelPluginSite.qoder;
    if (!pluginPatLoginApprovedSites.contains(site) ||
        !identical(
          PluginPackageCatalog.builtIn.release(release.version),
          release,
        )) {
      throw const PluginDesktopLoginException(
        PluginDesktopLoginFailure.notApproved,
      );
    }
    final accounts = PluginAccountManager(
      secretStore: vault.store,
      coordination: vault.coordination,
      loginAdapter: PluginDesktopLoginAdapter.qoderPat(
        confirmPatUser: confirm,
        isSecureStorageAvailable: vault.checkAvailable,
        prompt: prompt,
        exchange: QoderPatBridge(
          release: release,
          runtime: runtime,
          packageDirectory: packageDirectory,
        ).exchange,
      ),
    );
    try {
      return await accounts.login(site);
    } finally {
      await accounts.close();
    }
  }
}

Future<bool> confirmQoderPatLogin(
  BuildContext context, {
  required String version,
  Future<void>? cancelled,
}) async {
  final l10n = context.l10n;
  final result = await showIdeInputDialog(
    context,
    message: l10n.qoderPatConfirmTitle,
    detail: l10n.qoderPatConfirmDetail(version),
    buttons: [l10n.qoderPatSignInAction],
    dismiss: cancelled,
  );
  return result?.button == 0;
}

Future<String?> promptQoderPat(BuildContext context, Future<void> cancelled) {
  final result = Completer<String?>();
  unawaited(
    showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: context.l10n.commonDismiss,
      barrierColor: const Color(0x80000000),
      transitionDuration: Duration.zero,
      pageBuilder: (_, _, _) => _QoderPatPromptDialog(
        cancelled: cancelled,
        onComplete: (value) {
          if (!result.isCompleted) result.complete(value);
        },
      ),
    ).then<void>(
      (_) {
        if (!result.isCompleted) result.complete(null);
      },
      onError: (Object _, StackTrace _) {
        if (!result.isCompleted) result.complete(null);
      },
    ),
  );
  return result.future;
}

void _closeOwnRoute(BuildContext context) {
  final route = ModalRoute.of(context);
  if (route == null || !route.isActive) return;
  final navigator = Navigator.of(context);
  if (route.isCurrent) {
    navigator.pop();
  } else {
    navigator.removeRoute(route);
  }
}

class _QoderPatPromptDialog extends StatefulWidget {
  const _QoderPatPromptDialog({
    required this.cancelled,
    required this.onComplete,
  });

  final Future<void> cancelled;
  final ValueChanged<String?> onComplete;

  @override
  State<_QoderPatPromptDialog> createState() => _QoderPatPromptDialogState();
}

class _QoderPatPromptDialogState extends State<_QoderPatPromptDialog> {
  final TextEditingController _controller = TextEditingController();
  final FocusNode _focus = FocusNode();
  bool _done = false;
  bool _invalid = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_focusChanged);
    unawaited(
      widget.cancelled.then<void>(
        (_) => _cancel(),
        onError: (Object _, StackTrace _) => _cancel(),
      ),
    );
  }

  @override
  void dispose() {
    _controller.clear();
    _controller.dispose();
    _focus.removeListener(_focusChanged);
    _focus.dispose();
    if (!_done) {
      _done = true;
      widget.onComplete(null);
    }
    super.dispose();
  }

  void _focusChanged() {
    if (mounted) setState(() {});
  }

  void _cancel() {
    if (_done) return;
    _done = true;
    _controller.clear();
    _closeOwnRoute(context);
    widget.onComplete(null);
  }

  void _submit() {
    if (_done || !mounted) return;
    final token = _controller.text;
    if (!isValidQoderPat(token)) {
      setState(() => _invalid = true);
      return;
    }
    _done = true;
    _controller.clear();
    _closeOwnRoute(context);
    widget.onComplete(token);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return _QoderDialogFrame(
      title: l10n.qoderPatPromptTitle,
      onCancel: _cancel,
      onSubmit: _submit,
      actions: [
        IdeButton(label: l10n.qoderPatSignInAction, onPressed: _submit),
        IdeButton(
          label: l10n.commonCancel,
          secondary: true,
          onPressed: _cancel,
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l10n.qoderPatPromptLead, style: _dialogText()),
          const SizedBox(height: 12),
          _field(context, l10n),
        ],
      ),
    );
  }

  Widget _field(BuildContext context, AppLocalizations l10n) {
    final foreground = themeColors['editorWidget.foreground'];
    final style = TextStyle(
      fontSize: 13,
      height: 18 / 13,
      leadingDistribution: TextLeadingDistribution.even,
      color: IdeInputColors.foreground,
    );
    final outline = _invalid
        ? themeColors['inputValidation.errorBorder']
        : _focus.hasFocus
        ? IdeInputColors.focusBorder
        : IdeInputColors.border;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l10n.qoderPatPromptField,
          style: TextStyle(fontSize: 12, color: foreground),
        ),
        const SizedBox(height: 4),
        Container(
          decoration: BoxDecoration(
            color: IdeInputColors.background,
            border: Border.all(color: outline),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Actions(
            actions: {
              CopySelectionTextIntent: CallbackAction<CopySelectionTextIntent>(
                onInvoke: (_) => null,
              ),
            },
            child: TextField(
              controller: _controller,
              focusNode: _focus,
              autofocus: true,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              autofillHints: null,
              spellCheckConfiguration: const SpellCheckConfiguration.disabled(),
              smartDashesType: SmartDashesType.disabled,
              smartQuotesType: SmartQuotesType.disabled,
              contextMenuBuilder: (_, _) => const SizedBox.shrink(),
              keyboardType: TextInputType.visiblePassword,
              textInputAction: TextInputAction.done,
              minLines: 1,
              maxLines: 1,
              style: style,
              cursorColor: IdeInputColors.foreground,
              cursorWidth: 1,
              onChanged: (_) {
                if (_invalid) setState(() => _invalid = false);
              },
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                hintText: l10n.qoderPatPromptPlaceholder,
                hintStyle: style.copyWith(color: IdeInputColors.placeholder),
                hintMaxLines: 1,
                isDense: true,
                isCollapsed: true,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 6,
                  vertical: 4,
                ),
                border: InputBorder.none,
                visualDensity: VisualDensity.standard,
              ),
            ),
          ),
        ),
        if (_invalid) ...[
          const SizedBox(height: 4),
          Text(
            l10n.qoderPatPromptInvalid,
            style: TextStyle(
              fontSize: 11.5,
              height: 1.4,
              color: themeColors['errorForeground'],
            ),
          ),
        ],
      ],
    );
  }
}

class _QoderDialogFrame extends StatelessWidget {
  const _QoderDialogFrame({
    required this.title,
    required this.child,
    required this.actions,
    required this.onCancel,
    this.onSubmit,
  });

  final String title;
  final Widget child;
  final List<Widget> actions;
  final VoidCallback onCancel;
  final VoidCallback? onSubmit;

  @override
  Widget build(BuildContext context) {
    final colors = themeColors;
    final border = colors.get('widget.border');
    final shadow = colors.get('widget.shadow');
    final foreground = colors['editorWidget.foreground'];
    final size = MediaQuery.sizeOf(context);
    final width = math.min(520.0, math.max(0.0, size.width - 24));
    final maxHeight = math.max(0.0, size.height - 24);
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): onCancel,
        const SingleActivator(LogicalKeyboardKey.enter): ?onSubmit,
      },
      child: Focus(
        autofocus: true,
        child: Align(
          alignment: const Alignment(0, -0.5),
          child: Material(
            type: MaterialType.transparency,
            child: Container(
              width: width,
              constraints: BoxConstraints(maxHeight: maxHeight),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: colors['editorWidget.background'],
                border: border == null ? null : Border.all(color: border),
                borderRadius: BorderRadius.circular(12),
                boxShadow: [
                  const BoxShadow(color: Color(0x26000000), blurRadius: 20),
                  if (shadow != null) BoxShadow(color: shadow, blurRadius: 8),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.only(left: 12, top: 4),
                          child: Text(
                            title,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: foreground,
                            ),
                          ),
                        ),
                      ),
                      IdeActionButton(
                        icon: Codicons.close,
                        tooltip: context.l10n.dialogCloseDialog,
                        onPressed: onCancel,
                      ),
                    ],
                  ),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                      child: child,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 16, 8, 4),
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 8,
                      runSpacing: 8,
                      children: actions,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

TextStyle _dialogText() => TextStyle(
  fontSize: 13,
  height: 20 / 13,
  color: themeColors['editorWidget.foreground'],
);
