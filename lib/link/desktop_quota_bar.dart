import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../chat/floating/floating_layer.dart';
import '../chat/panels/limit_reset_panel.dart' show resetTime;
import '../chat/widgets/hover_builder.dart';
import '../ide/ide_hover.dart';
import '../ide/ide_menu.dart' show IdeMenuColors;
import '../l10n/l10n.dart';
import '../models/codex/codex_quota_format.dart';
import '../models/codex/codex_usage.dart' show CodexWindow;
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import '../theme/theme_optical_widgets.dart';
import '../theme/theme_surface_style.dart';
import '../theme/workbench_theme.dart' show themeColors;

/// The quota of the host's selected model (its accounts', its plugin's or
/// Claude's plan's, see LinkQuota), not of any accounts on this device; as
/// ChatQuotaBar shows this computer's.
class DesktopQuotaBar extends StatefulWidget {
  const DesktopQuotaBar({
    super.key,
    required this.snapshot,
    required this.onRefresh,
  });

  final Map<String, Object?> snapshot;
  final Future<void> Function() onRefresh;

  @override
  State<DesktopQuotaBar> createState() => _DesktopQuotaBarState();
}

class _DesktopQuotaBarState extends State<DesktopQuotaBar> {
  final _tapRegion = Object();
  final _focus = FocusNode(skipTraversal: true);

  /// Tells the panel, which is in the overlay, to be built again.
  final _revision = ValueNotifier<int>(0);
  bool _open = false;
  bool _refreshing = false;
  bool _refreshFailed = false;

  void _setOpen(bool open) {
    if (_open == open) return;
    setState(() => _open = open);
  }

  @override
  void didUpdateWidget(DesktopQuotaBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Not while this is being built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _revision.value++;
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    _revision.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      _refreshFailed = false;
    });
    _revision.value++;
    try {
      await widget.onRefresh();
    } on Object {
      if (mounted) _refreshFailed = true;
    } finally {
      if (mounted) {
        setState(() => _refreshing = false);
        _revision.value++;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = _Snapshot.of(widget.snapshot);
    if (snapshot == null) return const SizedBox.shrink();
    final l10n = context.l10n;
    final now = DateTime.now();
    final accounts = snapshot.accounts;
    final active = accounts.where((account) => account.enabled).toList();
    // Subscription quotas have one unnamed entry and no account routing;
    // a plugin may not say which of its accounts is in use.
    final current =
        active
            .where((account) => account.current || account.name == null)
            .firstOrNull ??
        active.firstOrNull;
    final windows = current?.windows ?? const <CodexWindow>[];
    final back = snapshot.back;
    final backAt = back != null && back.isAfter(now)
        ? resetTime(back, l10n, now: now)
        : null;
    final label = backAt != null
        ? (accounts.length > 1
              ? l10n.quotaBarAllOut(backAt)
              : l10n.quotaBarBackAt(backAt))
        : accounts.isNotEmpty && active.isEmpty
        ? l10n.quotaBarNone
        : [
            if (current?.name case final email? when accounts.length > 1)
              email.split('@').first,
            if (windows.isEmpty) l10n.modelsAccountQuotaUnknown,
            for (final (index, window) in windows.indexed)
              l10n.quotaBarWindowLeft(
                quotaLabelBeforeText(l10n, _windowName(l10n, window, index)),
                window.leftPercent.round(),
              ),
            if (active.length > 1)
              l10n.quotaBarAvailable(
                active
                    .where((account) => !(account.until?.isAfter(now) ?? false))
                    .length,
                active.length,
              ),
          ].join(' · ');
    final warn =
        backAt != null ||
        (accounts.isNotEmpty && active.isEmpty) ||
        windows.any((window) => window.leftPercent <= 10);
    return FloatingLayer(
      visible: _open,
      tapRegionGroupId: _tapRegion,
      onTapOutside: () => _setOpen(false),
      builder: (context) => ListenableBuilder(
        listenable: _revision,
        builder: (context, _) => _panel(context),
      ),
      child: TapRegion(
        groupId: _tapRegion,
        child: _pill(snapshot.provider, label, warn),
      ),
    );
  }

  Widget _pill(String provider, String label, bool warn) {
    final color = warn ? AppColors.caution : AppColors.textFaint;
    final colors = themeColors;
    final style = ThemeSurfaceStyle.current;
    return FocusableActionDetector(
      focusNode: _focus,
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.escape): DismissIntent(),
      },
      actions: {
        DismissIntent: CallbackAction<DismissIntent>(
          onInvoke: (_) {
            _setOpen(false);
            return null;
          },
        ),
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          _focus.requestFocus();
          _setOpen(!_open);
        },
        child: Semantics(
          button: true,
          label: '$provider: $label',
          excludeSemantics: true,
          child: HoverBuilder(
            cursor: SystemMouseCursors.click,
            builder: (context, hovered) {
              final lit = !warn && style != null && (_open || hovered);
              final shown = lit ? AppColors.textPrimary : color;
              return OpticalControlSurface(
                tier: OpticalControlTier.menuTrigger,
                hovered: hovered,
                selected: _open,
                height: 22,
                padding: const EdgeInsets.symmetric(horizontal: 6),
                borderRadius: BorderRadius.circular(11),
                fallbackDecoration: BoxDecoration(
                  color: _open
                      ? colors['toolbar.activeBackground']
                      : hovered
                      ? colors['toolbar.hoverBackground']
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      warn ? Codicons.warning : Codicons.dashboard,
                      size: 13,
                      color: shown,
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: shown, fontSize: 12),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  /// Each account, how much of each window is used and when that starts
  /// over; the conversation's marked.
  Widget _panel(BuildContext context) {
    final snapshot = _Snapshot.of(widget.snapshot);
    if (snapshot == null) return const SizedBox.shrink();
    final l10n = context.l10n;
    final named = snapshot.accounts.any(
      (account) => account.windows.any((window) => window.name != null),
    );
    final faint = TextStyle(color: AppColors.textFaint, fontSize: 11);
    return OpticalDialogSurface.wrap(
      width: named ? 424 : 352,
      constraints: const BoxConstraints(maxHeight: 420),
      borderRadius: BorderRadius.circular(8),
      showTopHighlight: false,
      showTopAura: false,
      enableHoverRim: true,
      shadows: ThemeSurfaceStyle.current?.menuShadows,
      fallbackDecoration: BoxDecoration(
        color: IdeMenuColors.background,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: IdeMenuColors.border),
        boxShadow: themeColors.highContrast ? null : IdeHoverColors.shadow,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 6, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    snapshot.provider,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppColors.text,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IdeActionButton(
                  icon: Codicons.refresh,
                  tooltip: l10n.quotaBarRefresh,
                  iconSize: 14,
                  spinning: _refreshing,
                  onPressed: _refreshing ? null : () => unawaited(_refresh()),
                ),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              primary: false,
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_refreshFailed)
                    Text(
                      l10n.desktopLinkQuotaRefreshError,
                      style: TextStyle(
                        color: themeColors['errorForeground'],
                        fontSize: 11,
                      ),
                    ),
                  if (snapshot.accounts.isEmpty)
                    Text(l10n.modelsAccountQuotaUnknown, style: faint),
                  for (final account in snapshot.accounts)
                    _AccountQuota(
                      account: account,
                      labelWidth: named ? 128 : 56,
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// [window]'s name, the [index]th shown: as long as it is, and of what;
/// else the shorter or the longer.
String _windowName(AppLocalizations l10n, CodexWindow window, int index) =>
    quotaWindowLabel(
      l10n,
      window,
      fallback: index == 0
          ? l10n.modelsQuotaShortWindow
          : l10n.modelsQuotaLongWindow,
    );

class _AccountQuota extends StatelessWidget {
  const _AccountQuota({required this.account, required this.labelWidth});

  final _Account account;
  final double labelWidth;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final now = DateTime.now();
    final faint = TextStyle(color: AppColors.textFaint, fontSize: 11);
    final states = [
      if (!account.enabled) l10n.modelsAccountDisabled,
      if (account.until case final until? when until.isAfter(now))
        l10n.quotaBarBackAt(resetTime(until, l10n, now: now)),
    ];
    return Opacity(
      opacity: account.enabled ? 1 : 0.6,
      child: Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (account.name case final name?)
              Row(
                children: [
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: AppColors.text, fontSize: 12),
                    ),
                  ),
                  if (account.current) ...[
                    const SizedBox(width: 6),
                    Text(
                      l10n.quotaBarThisChat,
                      style: TextStyle(color: AppColors.accent, fontSize: 11),
                    ),
                  ],
                  if (account.plan case final plan?) ...[
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        plan,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: faint,
                      ),
                    ),
                  ],
                ],
              ),
            if (states.isNotEmpty)
              Text(
                states.join(' · '),
                style: TextStyle(color: AppColors.caution, fontSize: 11),
              ),
            if (account.windows.isEmpty)
              Text(l10n.modelsAccountQuotaUnknown, style: faint)
            else
              for (final (i, window) in account.windows.indexed)
                _WindowLine(
                  name: _windowName(l10n, window, i),
                  window: window,
                  labelWidth: labelWidth,
                ),
            if (account.error case final error?)
              Text(
                error,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: themeColors['errorForeground'],
                  fontSize: 11,
                ),
              ),
            if (account.updatedAt case final at?)
              Text(
                l10n.modelsQuotaLastUpdated(resetTime(at, l10n, now: now)),
                style: faint,
              ),
          ],
        ),
      ),
    );
  }
}

/// A window: a bar of what is used, how much, and when it starts over.
class _WindowLine extends StatelessWidget {
  const _WindowLine({
    required this.name,
    required this.window,
    required this.labelWidth,
  });

  final String name;
  final CodexWindow window;
  final double labelWidth;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final used = window.usedPercent.clamp(0.0, 100.0);
    final color = used >= 90
        ? themeColors['errorForeground']
        : used >= 70
        ? AppColors.caution
        : AppColors.added;
    final style = TextStyle(color: AppColors.textMuted, fontSize: 11);
    return Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Row(
        children: [
          SizedBox(
            width: labelWidth,
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
          const SizedBox(width: 8),
          Container(
            width: 64,
            height: 4,
            alignment: AlignmentDirectional.centerStart,
            decoration: BoxDecoration(
              color: AppColors.textFaint.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(2),
            ),
            child: FractionallySizedBox(
              widthFactor: used / 100,
              child: Container(
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              [
                l10n.modelsQuotaUsed(used.round()),
                if (window.resetsAt case final at?)
                  quotaResets(l10n, at, DateTime.now()),
              ].join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style.copyWith(
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// What the host told of its quota.
class _Snapshot {
  const _Snapshot(this.provider, this.back, this.accounts);

  static _Snapshot? of(Map<String, Object?> json) => switch (json) {
    {'provider': final String provider, 'accounts': final List<Object?> list} =>
      _Snapshot(provider, _time(json['back']), [
        for (final entry in list)
          if (entry case final Map<String, Object?> account) _Account(account),
      ]),
    _ => null,
  };

  final String provider;

  /// When one of them can take a request again, all being out.
  final DateTime? back;
  final List<_Account> accounts;
}

class _Account {
  _Account(Map<String, Object?> json)
    : name = _text(json['name']),
      plan = _text(json['plan']),
      current = json['current'] == true,
      enabled = json['off'] != true,
      until = _time(json['until']),
      updatedAt = _time(json['at']),
      error = _text(json['error']),
      windows = [
        if (json['windows'] case final List<Object?> windows)
          for (final window in windows)
            if (window
                case final Map<String, Object?> fields &&
                    {'left': final int left}
                when left >= 0 && left <= 100)
              CodexWindow(
                usedPercent: (100 - left).toDouble(),
                minutes: switch (fields['minutes']) {
                  final int minutes when minutes > 0 => minutes,
                  _ => null,
                },
                name: _text(fields['name']),
                resetsAt: _time(fields['resets']),
              ),
      ];

  final String? name;
  final String? plan;
  final bool current;
  final bool enabled;
  final DateTime? until;
  final DateTime? updatedAt;
  final String? error;
  final List<CodexWindow> windows;
}

String? _text(Object? value) =>
    value is String && value.isNotEmpty ? value : null;

DateTime? _time(Object? value) => switch (value) {
  final int ms when ms > 0 && ms <= 8640000000000000 =>
    DateTime.fromMillisecondsSinceEpoch(ms),
  _ => null,
};
