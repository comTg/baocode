import 'package:flutter/widgets.dart';

import '../../kernel/agent_kernel.dart';
import '../../kernel/kernel_types.dart';
import '../../l10n/l10n.dart';
import '../../orchestrator/orchestrator_board.dart' show orchestratorModeId;
import '../../theme/codicons.dart';

bool _isZh(BuildContext context) =>
    Localizations.maybeLocaleOf(context)?.languageCode == 'zh';

/// Orchestrator Mode, listed after the kernel's own modes: the app's, not a
/// kernel's.
KernelOption orchestratorModeOption(BuildContext context) => KernelOption(
  orchestratorModeId,
  'Orchestrator',
  Codicons.typeHierarchySub,
  _isZh(context)
      ? '多智能体协作编排，直接描述目标启动团队协作'
      : 'Multi-agent board orchestration; describe your goal directly',
);

/// What an empty composer says in Orchestrator Mode.
String orchestratorPlaceholder(BuildContext context) => _isZh(context)
    ? '直接描述目标，需指定模型/思考强度/适配器直接在对话里说…'
    : 'Describe your goal; specify any model, effort, or agent directly in chat…';

/// [option], one of [kernel]'s approvals, in the app's language: kernels
/// name them in English. Those not known here stay as they are, and the
/// modes (Agent, Ask, Plan) are named as they are in every language.
KernelOption localizedKernelOption(
  AppLocalizations l10n,
  String kernel,
  KernelChoiceKind kind,
  KernelOption option,
) {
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
