import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../chat/chat_session.dart';
import '../chat/floating/floating_layer.dart';
import '../chat/panels/limit_reset_panel.dart' show resetTime;
import '../chat/widgets/hover_builder.dart';
import '../ide/ide_hover.dart';
import '../ide/ide_menu.dart' show IdeMenuColors;
import '../kernel/agent_kernel.dart' show KernelChoiceKind;
import '../kernel/qoder/qoder_balance.dart';
import '../kernel/qoder/qoder_edition.dart';
import '../l10n/l10n.dart';
import '../models/codex/codex_quota_format.dart';
import '../models/codex/codex_service.dart';
import '../models/codex/codex_usage.dart';
import '../models/model_provider.dart';
import '../models/model_providers.dart';
import '../models/model_runtime.dart' show codexService;
import '../platform/app_platform.dart';
import '../remote/remote_location.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import '../theme/workbench_theme.dart' show themeColors;

/// Under the composer: its branch and the selected provider's quota.
/// Account-based upstreams show their available windows and accounts;
/// Qoder shows account Credits and the current conversation's ACP rounds.
/// Refreshes only while shown, and on demand from the details panel.
class ChatQuotaBar extends StatefulWidget {
  const ChatQuotaBar({
    super.key,
    required this.session,
    required this.branch,
    this.providers,
    this.codex,
    this.qoderBalance,
  });

  final ChatSession session;
  final Widget branch;
  final ModelProviders? providers;
  final CodexService? codex;
  final QoderBalanceService? qoderBalance;

  @override
  State<ChatQuotaBar> createState() => _ChatQuotaBarState();
}

class _ChatQuotaBarState extends State<ChatQuotaBar>
    with WidgetsBindingObserver {
  late ModelProviders _providers;
  late CodexService _codex;
  late QoderBalanceService _qoderBalance;

  /// The provider of the model picked, when its accounts are shown.
  String? _providerId;
  String? _modelId;
  QoderEdition? _edition;
  int? _qoderRounds;
  int _lastTurnEnd = 0;
  Timer? _poll;
  Timer? _reset;
  Timer? _qoderPoll;
  bool _hidden = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _listen();
  }

  void _listen() {
    _providers = widget.providers ?? ModelProviders.current;
    _codex = widget.codex ?? codexService;
    _qoderBalance = widget.qoderBalance ?? QoderBalanceService.current;
    widget.session.addListener(_sessionChanged);
    _providers.addListener(_providersChanged);
    _codex.addListener(_quotaChanged);
    _qoderBalance.addListener(_qoderChanged);
    _providerId = _provider?.id;
    _modelId = _model;
    _readQoderSelection();
    _watch();
    _watchQoder();
  }

  void _unlisten(ChatSession session) {
    session.removeListener(_sessionChanged);
    _providers.removeListener(_providersChanged);
    _codex.removeListener(_quotaChanged);
    _qoderBalance.removeListener(_qoderChanged);
  }

  @override
  void didUpdateWidget(ChatQuotaBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session ||
        oldWidget.providers != widget.providers ||
        oldWidget.codex != widget.codex ||
        oldWidget.qoderBalance != widget.qoderBalance) {
      _unlisten(oldWidget.session);
      _listen();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _unlisten(widget.session);
    _poll?.cancel();
    _reset?.cancel();
    _qoderPoll?.cancel();
    super.dispose();
  }

  /// The provider of the model picked, when it has ChatGPT accounts.
  ModelProvider? get _provider {
    final ref = parseModelRef(widget.session.selected(KernelChoiceKind.model));
    return switch (_providers.provider(ref?.provider)) {
      final provider?
          when provider.protocol.usesAccounts && provider.accounts.isNotEmpty =>
        provider,
      _ => null,
    };
  }

  String? get _modelRef => widget.session.selected(KernelChoiceKind.model);

  /// The model picked, by its id at its provider.
  String? get _model => parseModelRef(_modelRef)?.model;

  QoderEdition? get _qoderEdition {
    if (!AppPlatform.isDesktop) return null;
    final cwd = widget.session.kernelContext.cwd;
    if (cwd != null && RemoteLocation.hostOf(cwd) != null) return null;
    return switch (_providers.resolve(_modelRef)) {
      (final provider, final model) => provider.protocolOf(model).qoderEdition,
      _ => null,
    };
  }

  void _readQoderSelection() {
    _edition = _qoderEdition;
    _qoderRounds = switch (_edition) {
      final edition? => widget.session.qoderRoundCount(edition),
      _ => null,
    };
    _lastTurnEnd = widget.session.lastTurnEndSeq;
  }

  void _qoderChanged() {
    if (_edition != null) setState(() {});
  }

  void _watchQoder() {
    _qoderPoll?.cancel();
    _qoderPoll = null;
    final edition = _edition;
    if (edition == null || _hidden) return;
    unawaited(_qoderBalance.refresh(edition));
    _qoderPoll = Timer.periodic(QoderBalanceService.maxAge, (_) {
      unawaited(_qoderBalance.refresh(edition));
    });
  }

  /// Ignore streamed text. Selection, round count and turn completion are
  /// the only conversation changes relevant to the quota bar.
  void _sessionChanged({bool providersChanged = false}) {
    final id = _provider?.id;
    final model = _model;
    final previousEdition = _edition;
    final previousRounds = _qoderRounds;
    final previousEnd = _lastTurnEnd;
    _readQoderSelection();
    final providerChanged = id != _providerId;
    if (providersChanged ||
        providerChanged ||
        model != _modelId ||
        _edition != previousEdition ||
        _qoderRounds != previousRounds) {
      _providerId = id;
      _modelId = model;
      setState(() {});
    }
    if (providersChanged || providerChanged) _watch();
    if (_edition != previousEdition) {
      _watchQoder();
    } else if (_edition case final edition?
        when !_hidden && _lastTurnEnd != previousEnd) {
      // A turn may have changed the balance. Limit refreshes across chats.
      unawaited(
        _qoderBalance.refresh(edition, age: const Duration(seconds: 30)),
      );
    }
  }

  /// An account added or taken out of use: its quota asked for.
  void _providersChanged() => _sessionChanged(providersChanged: true);

  /// One learned may start over at another time.
  void _quotaChanged() {
    setState(() {});
    _watch(ask: false);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final hidden =
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached;
    if (hidden == _hidden) return;
    _hidden = hidden;
    _watch();
    _watchQoder();
  }

  /// Asks for the quota not known or old ([ask]), and times the next
  /// asking: every [CodexService.usageMaxAge], and as the first window
  /// starts over. None while the app is hidden.
  void _watch({bool ask = true}) {
    final provider = _provider;
    if (provider == null || _hidden) {
      _poll?.cancel();
      _poll = null;
      _reset?.cancel();
      _reset = null;
      return;
    }
    if (ask) _refresh(provider);
    _poll ??= Timer.periodic(CodexService.usageMaxAge, (_) {
      if (_provider case final provider?) _refresh(provider);
    });
    _reset?.cancel();
    _reset = null;
    final now = DateTime.now();
    DateTime? next;
    for (final account in provider.accounts) {
      for (final at in [
        ?_codex.limitedUntil(provider.id, account.id),
        for (final window
            in _codex.usage(provider.id, account.id)?.windows ??
                const <CodexWindow>[])
          ?window.resetsAt,
      ]) {
        if (at.isAfter(now) && (next == null || at.isBefore(next))) next = at;
      }
    }
    // Further on, the poll is there first.
    if (next != null && next.difference(now) < CodexService.usageMaxAge) {
      _reset = Timer(next.difference(now) + const Duration(seconds: 2), () {
        _reset = null;
        if (!mounted) return;
        setState(() {});
        _watch();
      });
    }
  }

  void _refresh(ModelProvider provider, {bool force = false}) {
    unawaited(
      _codex.refreshUsage(provider, force: force).catchError((Object error) {
        // Each account's failure is kept as its error.
        debugPrint('Quota of ${provider.name} not asked: $error');
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Widget pill;
    if (_edition case final edition?) {
      final loading = _qoderBalance.loading(edition);
      pill = QoderQuotaPill(
        key: ValueKey(edition),
        edition: edition,
        rounds: _qoderRounds,
        balance: _qoderBalance.snapshot(edition)?.balance,
        loading: loading,
        onRefresh: loading
            ? null
            : () => unawaited(_qoderBalance.refresh(edition, force: true)),
      );
    } else if (_provider case final provider?) {
      pill = _QuotaPill(
        provider: provider,
        codex: _codex,
        session: widget.session.sessionId,
        model: _model,
        onRefresh: () => _refresh(provider, force: true),
      );
    } else {
      return widget.branch;
    }
    return LayoutBuilder(
      builder: (context, constraints) => Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: 4,
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: math.min(240, constraints.maxWidth),
            ),
            child: widget.branch,
          ),
          Padding(
            padding: const EdgeInsets.only(left: 2),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: math.max(0, constraints.maxWidth - 2),
              ),
              child: pill,
            ),
          ),
        ],
      ),
    );
  }
}

/// Separate account-wide Credits from this conversation's ACP rounds.
class QoderQuotaPill extends StatelessWidget {
  const QoderQuotaPill({
    super.key,
    required this.edition,
    required this.rounds,
    required this.balance,
    required this.loading,
    required this.onRefresh,
    this.refreshError,
  });

  final QoderEdition edition;
  final int? rounds;
  final QoderBalance? balance;
  final bool loading;
  final VoidCallback? onRefresh;
  final String? refreshError;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final format = NumberFormat.decimalPattern(l10n.localeName);
    final roundLabel = switch (rounds) {
      final n? => l10n.qoderUsageRounds(n),
      _ => l10n.qoderUsageRoundsUnavailable,
    };
    final buckets = [
      if (balance?.plan case final n?) (l10n.qoderUsagePlan, n),
      if (balance?.addOn case final n?) (l10n.qoderUsageAddOn, n),
      if (balance?.organization case final n?) (l10n.qoderUsageOrganization, n),
    ];
    final unavailable = loading
        ? l10n.qoderUsageLoading
        : l10n.modelsAccountQuotaUnknown;
    final summary = buckets.isEmpty
        ? unavailable
        : l10n.qoderUsageCredits(
            buckets.first.$1,
            format.format(buckets.first.$2),
          );
    final warn = balance?.exceeded == true;
    return QuotaPill(
      provider: edition.label,
      label: '${edition.label} · $summary · $roundLabel',
      warn: warn,
      panel: (context) => QuotaDetailsPanel(
        provider: edition.label,
        onRefresh: onRefresh,
        children: [
          const SizedBox(height: 6),
          if (refreshError case final error?) Text(error),
          if (buckets.isEmpty)
            Text(unavailable)
          else
            for (final (name, amount) in buckets)
              Text(l10n.qoderUsageCredits(name, format.format(amount))),
          if (warn) Text(l10n.qoderUsageExceeded),
          const Divider(),
          Text(roundLabel),
        ],
      ),
    );
  }
}

/// How much the conversation's account has left; a click lists them all.
class _QuotaPill extends StatelessWidget {
  const _QuotaPill({
    required this.provider,
    required this.codex,
    required this.session,
    required this.model,
    required this.onRefresh,
  });

  final ModelProvider provider;
  final CodexService codex;
  final String? session;

  /// The model picked: where an account's quota is of some models
  /// (Antigravity's groups), only those it draws on show.
  final String? model;
  final VoidCallback onRefresh;

  /// Each account's short name: its address's before the @, numbered
  /// where two are alike.
  static Map<String, String> _names(List<ProviderAccount> accounts) {
    String short(ProviderAccount account) {
      final name = account.displayName.split('@').first;
      return name.characters.length > 16
          ? '${name.characters.take(15)}…'
          : name;
    }

    final names = [for (final account in accounts) short(account)];
    return {
      for (final (index, account) in accounts.indexed)
        account.id: names.where((name) => name == names[index]).length > 1
            ? '${names[index]} (${index + 1})'
            : names[index],
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final now = DateTime.now();
    final inUse = [
      for (final account in provider.accounts)
        if (account.enabled && !codex.signedOut(provider.id, account.id))
          account,
    ];
    final free = inUse
        .where(
          (account) =>
              codex.limitedUntilFor(provider.id, account.id, model: model) ==
              null,
        )
        .length;
    final current = codex.accountForModel(
      provider,
      session: session,
      model: model,
    );
    final back = codex.backAtFor(provider, model: model);
    final usage = current == null ? null : codex.usage(provider.id, current.id);
    final String label;
    final bool warn;
    if (back != null) {
      warn = true;
      label = l10n.quotaBarAllOut(resetTime(back.toLocal(), l10n, now: now));
    } else if (current == null) {
      warn = true;
      label = l10n.quotaBarNone;
    } else {
      label = [
        if (provider.accounts.length > 1)
          ?_names(provider.accounts)[current.id],
        if (usage == null || usage.windows.isEmpty)
          l10n.modelsAccountQuotaUnknown
        else
          for (final (i, window) in usage.windowsFor(model).indexed)
            l10n.quotaBarWindowLeft(
              quotaLabelBeforeText(l10n, _windowName(l10n, usage, window, i)),
              window.leftPercent.round(),
            ),
        if (inUse.length > 1) l10n.quotaBarAvailable(free, inUse.length),
      ].join(' · ');
      warn = (usage?.windowsFor(model) ?? const <CodexWindow>[]).any(
        (window) => window.usedPercent >= 90,
      );
    }
    return QuotaPill(
      provider: provider.name,
      label: label,
      warn: warn,
      panel: (context) => _QuotaPanel(
        provider: provider,
        codex: codex,
        session: session,
        model: model,
        onRefresh: onRefresh,
      ),
    );
  }
}

/// The shared quota summary and its anchored details panel.
class QuotaPill extends StatefulWidget {
  const QuotaPill({
    super.key,
    required this.provider,
    required this.label,
    required this.warn,
    required this.panel,
  });

  final String provider;
  final String label;
  final bool warn;
  final WidgetBuilder panel;

  @override
  State<QuotaPill> createState() => _QuotaPillState();
}

class _QuotaPillState extends State<QuotaPill> {
  final _tapRegion = Object();
  final _focus = FocusNode(skipTraversal: true);
  bool _open = false;

  void _setOpen(bool open) {
    if (_open == open) return;
    setState(() => _open = open);
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final label = widget.label;
    final warn = widget.warn;
    final color = warn ? AppColors.caution : AppColors.textFaint;
    final colors = themeColors;
    Widget pill = HoverBuilder(
      cursor: SystemMouseCursors.click,
      builder: (context, hovered) => Container(
        height: 22,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        decoration: BoxDecoration(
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
              color: color,
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: color, fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
    pill = FocusableActionDetector(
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
          label: '${widget.provider}: $label',
          excludeSemantics: true,
          child: pill,
        ),
      ),
    );
    return FloatingLayer(
      visible: _open,
      tapRegionGroupId: _tapRegion,
      onTapOutside: () => _setOpen(false),
      builder: widget.panel,
      child: TapRegion(groupId: _tapRegion, child: pill),
    );
  }
}

/// [window]'s name, the [index]th of [usage]'s shown: as long as it is,
/// and of what; else the shorter or the longer.
String _windowName(
  AppLocalizations l10n,
  CodexUsage usage,
  CodexWindow window,
  int index,
) => quotaWindowLabel(
  l10n,
  window,
  fallback: identical(window, usage.secondary) || index > 0
      ? l10n.modelsQuotaLongWindow
      : l10n.modelsQuotaShortWindow,
);

/// Each account, how much of each window it has left and when that
/// starts over; the conversation's marked.
class _QuotaPanel extends StatelessWidget {
  const _QuotaPanel({
    required this.provider,
    required this.codex,
    required this.session,
    required this.model,
    required this.onRefresh,
  });

  final ModelProvider provider;
  final CodexService codex;
  final String? session;
  final String? model;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ListenableBuilder(
      listenable: codex,
      builder: (context, _) {
        final current = codex
            .accountForModel(provider, session: session, model: model)
            ?.id;
        return QuotaDetailsPanel(
          provider: provider.name,
          onRefresh: onRefresh,
          children: [
            for (final account in provider.accounts)
              if (codex.usage(provider.id, account.id) case final usage)
                QuotaAccountDetails(
                  key: ValueKey(account.id),
                  name: account.displayName,
                  enabled: account.enabled,
                  current: account.id == current,
                  plan: usage?.plan ?? account.plan,
                  updatedAt: usage?.at,
                  error: codex.error(provider.id, account.id),
                  limitedUntil: codex.limitedUntilFor(
                    provider.id,
                    account.id,
                    model: model,
                  ),
                  windows: [
                    if (usage != null)
                      for (final (i, window) in usage.windows.indexed)
                        (
                          label: _windowName(l10n, usage, window, i),
                          window: window,
                        ),
                  ],
                ),
          ],
        );
      },
    );
  }
}

class QuotaDetailsPanel extends StatelessWidget {
  const QuotaDetailsPanel({
    super.key,
    required this.provider,
    required this.onRefresh,
    required this.children,
  });

  final String provider;
  final VoidCallback? onRefresh;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
    width: 320,
    constraints: const BoxConstraints(maxHeight: 420),
    decoration: BoxDecoration(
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
                  provider,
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
                tooltip: context.l10n.quotaBarRefresh,
                iconSize: 14,
                onPressed: onRefresh,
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
              children: children,
            ),
          ),
        ),
      ],
    ),
  );
}

class QuotaAccountDetails extends StatelessWidget {
  const QuotaAccountDetails({
    super.key,
    required this.name,
    required this.windows,
    this.enabled = true,
    this.current = false,
    this.plan,
    this.updatedAt,
    this.error,
    this.limitedUntil,
  });

  final String? name;
  final List<({String label, CodexWindow window})> windows;
  final bool enabled;
  final bool current;
  final String? plan;
  final DateTime? updatedAt;
  final String? error;
  final DateTime? limitedUntil;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final now = DateTime.now();
    final faint = TextStyle(color: AppColors.textFaint, fontSize: 11);
    final states = [
      if (!enabled) l10n.modelsAccountDisabled,
      if (limitedUntil case final until?)
        l10n.quotaBarBackAt(resetTime(until.toLocal(), l10n, now: now)),
    ];
    return Opacity(
      opacity: enabled ? 1 : 0.6,
      child: Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (name case final name?)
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
                  if (current) ...[
                    const SizedBox(width: 6),
                    Text(
                      l10n.quotaBarThisChat,
                      style: TextStyle(color: AppColors.accent, fontSize: 11),
                    ),
                  ],
                  if (plan case final plan?) ...[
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
            if (windows.isEmpty)
              Text(l10n.modelsAccountQuotaUnknown, style: faint)
            else
              for (final (:label, :window) in windows)
                _WindowLine(name: label, window: window),
            if (error case final error?)
              Text(
                error,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: themeColors['errorForeground'],
                  fontSize: 11,
                ),
              ),
            if (updatedAt case final at?)
              Text(
                l10n.modelsQuotaLastUpdated(
                  resetTime(at.toLocal(), l10n, now: now),
                ),
                style: faint,
              ),
          ],
        ),
      ),
    );
  }
}

/// A window: a bar of what is left, how much, and when it starts over.
class _WindowLine extends StatelessWidget {
  const _WindowLine({required this.name, required this.window});

  final String name;
  final CodexWindow window;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final left = window.leftPercent;
    final color = left <= 10
        ? themeColors['errorForeground']
        : left <= 30
        ? AppColors.caution
        : AppColors.added;
    final style = TextStyle(color: AppColors.textMuted, fontSize: 11);
    return Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Row(
        children: [
          SizedBox(
            width: window.name == null ? 52 : 112,
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
          Container(
            width: 72,
            height: 4,
            alignment: AlignmentDirectional.centerStart,
            decoration: BoxDecoration(
              color: AppColors.textFaint.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(2),
            ),
            child: FractionallySizedBox(
              widthFactor: left / 100,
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
                l10n.modelsQuotaRemaining(left.round()),
                if (window.resetsAt case final at?)
                  quotaResets(l10n, at, DateTime.now()),
              ].join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style,
            ),
          ),
        ],
      ),
    );
  }
}
