import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../channel/channel_setup.dart' show ChannelSetup;
import '../../kernel/agent_kernel.dart';
import '../../kernel/kernel_types.dart';
import '../../kernel/qoder/qoder_balance.dart';
import '../../kernel/qoder/qoder_edition.dart';
import '../../kernel/qoder/qoder_models.dart';
import '../../l10n/l10n.dart';
import '../../models/model_provider.dart'
    show ProviderModel, ProviderProtocol, parseModelRef;
import '../../models/model_providers.dart';
import '../../models/model_runtime.dart' show codexService;
import '../../models/model_welcome.dart';
import '../../platform/app_platform.dart';
import '../../remote/remote_location.dart';
import '../../settings/settings_dialog.dart'
    show SettingsOpener, SettingsSection;
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../chat_session.dart';
import '../resume_after_reset.dart';
import '../widgets/hover_builder.dart';
import 'composer_picker.dart';

/// The pill that picks [session]'s model, each model's settings (its
/// effort, its context) beside it: the composer's, and the one a plan is
/// started with. With no model to run on, one that sets a model up
/// ([showModelWelcome]); nothing where the kernel picks no model.
class SessionModelPicker extends StatelessWidget {
  const SessionModelPicker({
    super.key,
    required this.session,
    this.pickerKey,
    this.tooltip,
    this.tapRegionGroupId,
    this.focusNode,
    this.qoderBalance,
    this.providers,
  });

  final ChatSession session;
  final QoderBalanceService? qoderBalance;
  final ModelProviders? providers;

  QoderBalanceService get _qoderService =>
      qoderBalance ?? QoderBalanceService.current;
  ModelProviders get _providers => providers ?? ModelProviders.current;

  /// The picker's own, to open it from a keybinding.
  final GlobalKey<ComposerPickerState>? pickerKey;

  /// See [ComposerPicker.tooltip], [ComposerPicker.tapRegionGroupId] and
  /// [ComposerPicker.focusNode].
  final String? tooltip;
  final Object? tapRegionGroupId;
  final FocusNode? focusNode;

  /// The model with its settings, e.g. "Opus · 1M · High": the context
  /// only when it is not the standard one; its upstream before it only
  /// when another upstream has a model of its name. The one answering in
  /// its place ([fallback]) in its stead.
  String _label(
    KernelOption model,
    List<KernelOption> options, {
    String? fallback,
  }) => [
    if (fallback == null)
      if (model.group case final group?
          when options.any(
            (other) =>
                other.label == model.label && other.group?.id != group.id,
          ))
        group.label,
    fallback ?? model.label,
    for (final setting in session.modelSettings(model.id))
      if (setting.selected case final selected?
          when setting.kind != KernelChoiceKind.context ||
              selected != setting.options.first)
        selected.label,
  ].join(' · ');

  /// Beside a model of the account's plan, last: whether an agent stopped
  /// at its usage limit goes on by itself once it resets. Not where it
  /// cannot be set.
  ModelSettingChoice? _resumeAfterLimit(BuildContext context, String model) {
    final write = ResumeAfterResetSetting.write;
    if (write == null || !session.continuesAfterLimit(model)) return null;
    final on = KernelOption(
      'on',
      context.l10n.resumeAfterLimitToggle,
      Icons.schedule_send_rounded,
      '',
    );
    final enabled = ResumeAfterResetSetting.current();
    return ModelSettingChoice(
      kind: null,
      options: [on],
      selected: enabled ? on : null,
      toggle: true,
      onSelected: (_) => write(!enabled),
    );
  }

  /// Beside a model of ChatGPT accounts, last: whether an account out of
  /// quota uses up a reset credit of its own by itself.
  ModelSettingChoice? _autoResetCredits(BuildContext context, String model) {
    final providers = _providers;
    final provider = providers.provider(parseModelRef(model)?.provider);
    // Reset credits are ChatGPT's.
    if (provider == null || provider.protocol != ProviderProtocol.codex) {
      return null;
    }
    final on = KernelOption(
      'on',
      context.l10n.autoResetCreditsToggle,
      Icons.restart_alt_rounded,
      '',
    );
    final enabled = provider.autoResetCredits;
    return ModelSettingChoice(
      kind: null,
      options: [on],
      selected: enabled ? on : null,
      toggle: true,
      onSelected: (_) => unawaited(() async {
        final now = providers.provider(provider.id) ?? provider;
        await providers.save(now.copyWith(autoResetCredits: !enabled));
        // Turned on: one out of quota already uses its credit now.
        if (!enabled) {
          await codexService.refreshUsage(
            providers.provider(provider.id) ?? now,
          );
        }
      }()),
    );
  }

  (QoderEdition, ProviderModel)? _qoderModel(KernelOption option) {
    // Options already use the endpoint's exact model ref. Do not fall back
    // to another model (as resolve() can) when attaching a price to a row.
    final ref = parseModelRef(option.id);
    final provider = _providers.provider(ref?.provider);
    final model = ref == null ? null : provider?.model(ref.model);
    if (provider == null || model == null) return null;
    final edition = provider.protocolOf(model).qoderEdition;
    return edition == null ? null : (edition, model);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      ?ResumeAfterResetSetting.changes,
      _providers,
      if (AppPlatform.isDesktop) _qoderService,
    ]),
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    final model = session.models;
    final l10n = context.l10n;
    if (model == null) {
      if (!session.health.noModel) return const SizedBox.shrink();
      return _SetUpPill(
        label: l10n.modelSetUp,
        onTap: () => unawaited(showModelWelcome(context)),
      );
    }
    // Another answering in the picked one's place: its name, cautioned,
    // the picked one a click away.
    final fallback = session.fallbackModel;
    final picked = model.selected.label;
    final cwd = session.kernelContext.cwd;
    final local =
        AppPlatform.isDesktop &&
        (cwd == null || RemoteLocation.hostOf(cwd) == null);
    final format = local ? NumberFormat.decimalPattern(l10n.localeName) : null;
    return ComposerPicker(
      key: pickerKey,
      options: model.options,
      selected: model.selected,
      label: _label(model.selected, model.options, fallback: fallback),
      foreground: fallback == null ? null : AppColors.caution,
      describes: false,
      onOpened: !local
          ? null
          : () {
              // Ask when the user opens the picker, including from a non-Qoder model.
              for (final edition
                  in model.options
                      .map(_qoderModel)
                      .nonNulls
                      .map((m) => m.$1)
                      .toSet()) {
                unawaited(_qoderService.refresh(edition));
              }
            },
      rowAccessory: format == null
          ? null
          : (option) {
              if (_qoderModel(option) case (final edition, final model)
                  when model.id != QoderModels.automatic.id ||
                      model.label != QoderModels.automatic.label) {
                if (_qoderService.snapshot(edition)?.modelFactors[model.id]
                    case final factor?) {
                  final value = format.format(factor);
                  return Tooltip(
                    message: l10n.qoderUsageFactor(value),
                    child: Text(
                      '$value×',
                      style: TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 11,
                      ),
                    ),
                  );
                }
              }
              return null;
            },
      settingsOf: (option) => [
        ...session.modelSettings(option.id),
        ?_resumeAfterLimit(context, option.id),
        ?_autoResetCredits(context, option.id),
      ],
      tooltip: fallback == null
          ? tooltip
          : l10n.modelsFallbackHint(picked, fallback),
      menuWidth: 260,
      searchPlaceholder: l10n.modelsSearch,
      footers: [
        if (fallback != null)
          (
            label: l10n.modelsFallbackSwitchBack(picked),
            icon: Icons.undo_rounded,
            onTap: session.endModelFallback,
          ),
        if (SettingsOpener.maybeOf(context) case final open?)
          (
            label: ChannelSetup.channelBuild
                ? l10n.channelAccountTitle
                : l10n.modelsManage,
            icon: Icons.tune_rounded,
            onTap: () => open(SettingsSection.models),
          ),
      ],
      tapRegionGroupId: tapRegionGroupId,
      focusNode: focusNode,
      onSelected: model.onSelected,
    );
  }
}

/// In the model's place while there is none: as its pill, in the accent,
/// a click away from setting one up.
class _SetUpPill extends StatelessWidget {
  const _SetUpPill({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = AppColors.accent;
    return HoverBuilder(
      cursor: SystemMouseCursors.click,
      builder: (context, hovered) => GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          height: 22,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: accent.withValues(alpha: hovered ? .2 : .12),
            border: Border.all(color: accent.withValues(alpha: .4)),
            borderRadius: BorderRadius.circular(11),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Codicons.sparkle, size: 13, color: accent),
              const SizedBox(width: 4),
              Text(label, style: TextStyle(color: accent, fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }
}
