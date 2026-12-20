import 'package:flutter/widgets.dart';

import '../../ide/ide_spinning.dart';
import '../../kernel/agent_kernel.dart';
import '../../kernel/kernel_types.dart';
import '../../l10n/l10n.dart';
import '../../theme/codicons.dart';

/// [option], one of [kernel]'s approvals, in the app's language: kernels
/// name them in English. Those not known here stay as they are, and the
/// modes (Agent, Ask, Plan) are named as they are in every language.
KernelOption localizedKernelOption(
  AppLocalizations l10n,
  String kernel,
  KernelChoiceKind kind,
  KernelOption option,
) {
  if ((kernel, kind, option.id) ==
      ('claude-code', KernelChoiceKind.permission, 'qoderFullAccessPending')) {
    return KernelOption(
      option.id,
      l10n.composerApprovalFullAccess,
      option.icon,
      l10n.mobileStatusStarting,
      caution: option.caution,
      iconBuilder: (double size, Color color) =>
          IdeSpinning(Icon(Codicons.loading, size: size, color: color)),
    );
  }
  final text = switch ((kernel, kind, option.id)) {
    ('claude-code', KernelChoiceKind.permission, 'default') => (
      l10n.composerApprovalDefault,
      l10n.composerApprovalDefaultDetail,
    ),
    ('claude-code', KernelChoiceKind.permission, 'acceptEdits') => (
      l10n.composerApprovalAcceptEdits,
      l10n.composerApprovalAcceptEditsDetail,
    ),
    ('claude-code', KernelChoiceKind.permission, 'auto') => (
      l10n.composerApprovalAuto,
      l10n.composerApprovalAutoDetail,
    ),
    ('claude-code', KernelChoiceKind.permission, 'dontAsk') => (
      l10n.composerApprovalDontAsk,
      l10n.composerApprovalDontAskDetail,
    ),
    ('claude-code', KernelChoiceKind.permission, 'bypassPermissions') => (
      l10n.composerApprovalFullAccess,
      l10n.composerApprovalFullAccessDetail,
    ),
    ('codex', KernelChoiceKind.permission, 'on-request') => (
      l10n.codexApprovalOnRequest,
      l10n.codexApprovalOnRequestDetail,
    ),
    ('codex', KernelChoiceKind.permission, 'untrusted') => (
      l10n.codexApprovalUntrusted,
      l10n.codexApprovalUntrustedDetail,
    ),
    ('codex', KernelChoiceKind.permission, 'auto-review') => (
      l10n.composerApprovalAuto,
      l10n.codexApprovalAutoDetail,
    ),
    ('codex', KernelChoiceKind.permission, 'sandbox-only') => (
      l10n.codexApprovalSandboxOnly,
      l10n.codexApprovalSandboxOnlyDetail,
    ),
    ('codex', KernelChoiceKind.permission, 'full-access') => (
      l10n.composerApprovalFullAccess,
      l10n.codexApprovalFullAccessDetail,
    ),
    _ => null,
  };
  if (text == null) return option;
  return KernelOption(
    option.id,
    text.$1,
    option.icon,
    text.$2,
    caution: option.caution,
    iconBuilder: option.iconBuilder,
  );
}
