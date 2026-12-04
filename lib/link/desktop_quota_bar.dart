import 'dart:async';

import 'package:flutter/material.dart';

import '../chat/panels/limit_reset_panel.dart' show resetTime;
import '../kernel/qoder/qoder_balance.dart' show QoderBalance;
import '../kernel/qoder/qoder_edition.dart';
import '../l10n/l10n.dart';
import '../models/codex/codex_quota_format.dart';
import '../models/codex/codex_usage.dart' show CodexWindow;
import '../workspace/chat_quota_bar.dart';

/// The quota of the host's selected model, not of any accounts on this device.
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
  bool _refreshing = false;
  bool _refreshFailed = false;

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      _refreshFailed = false;
    });
    try {
      await widget.onRefresh();
    } on Object {
      if (mounted) setState(() => _refreshFailed = true);
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    if (QoderEdition.ofKernelId(widget.snapshot['qoder']) case final edition?) {
      final loading = _refreshing || widget.snapshot['loading'] == true;
      final balance = switch (widget.snapshot['balance']) {
        final Map<String, Object?> fields => QoderBalance(
          plan: _credit(fields['plan']),
          addOn: _credit(fields['addOn']),
          organization: _credit(fields['organization']),
          exceeded: fields['exceeded'] == true,
        ),
        _ => null,
      };
      return QoderQuotaPill(
        edition: edition,
        rounds: switch (widget.snapshot['rounds']) {
          final int count when count >= 0 => count,
          _ => null,
        },
        balance: balance,
        loading: loading,
        onRefresh: loading ? null : () => unawaited(_refresh()),
        refreshError: _refreshFailed ? l10n.desktopLinkQuotaRefreshError : null,
      );
    }
    if (widget.snapshot case {
      'provider': final String provider,
      'accounts': final List<Object?> entries,
    }) {
      final now = DateTime.now();
      final accounts = [
        for (final entry in entries)
          if (entry case final Map<String, Object?> account) _Account(account),
      ];
      final back = _time(widget.snapshot['back']);
      final active = accounts.where((account) => account.enabled).toList();
      // Subscription quotas have one unnamed entry and no account routing.
      final current = active
          .where((account) => account.current || account.name == null)
          .firstOrNull;
      final windows = current?.windows ?? const <CodexWindow>[];
      String name(CodexWindow window, int index) => quotaWindowLabel(
        l10n,
        window,
        fallback: index == 0
            ? l10n.modelsQuotaShortWindow
            : l10n.modelsQuotaLongWindow,
      );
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
                  quotaLabelBeforeText(l10n, name(window, index)),
                  window.leftPercent.round(),
                ),
              if (active.length > 1)
                l10n.quotaBarAvailable(
                  active
                      .where(
                        (account) => !(account.until?.isAfter(now) ?? false),
                      )
                      .length,
                  active.length,
                ),
            ].join(' · ');
      return QuotaPill(
        provider: provider,
        label: label,
        warn:
            backAt != null ||
            (accounts.isNotEmpty && active.isEmpty) ||
            windows.any((window) => window.leftPercent <= 10),
        panel: (context) => QuotaDetailsPanel(
          provider: provider,
          onRefresh: _refreshing ? null : () => unawaited(_refresh()),
          children: [
            if (_refreshFailed) Text(l10n.desktopLinkQuotaRefreshError),
            if (accounts.isEmpty) Text(l10n.modelsAccountQuotaUnknown),
            for (final account in accounts)
              QuotaAccountDetails(
                name: account.name,
                enabled: account.enabled,
                current: account.current,
                plan: account.plan,
                updatedAt: account.updatedAt,
                error: account.error,
                limitedUntil: (account.until?.isAfter(now) ?? false)
                    ? account.until
                    : null,
                windows: [
                  for (final (index, window) in account.windows.indexed)
                    (label: name(window, index), window: window),
                ],
              ),
          ],
        ),
      );
    }
    return const SizedBox.shrink();
  }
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

num? _credit(Object? value) => value is num && value.isFinite ? value : null;

String? _text(Object? value) =>
    value is String && value.isNotEmpty ? value : null;

DateTime? _time(Object? value) => switch (value) {
  final int ms when ms > 0 && ms <= 8640000000000000 =>
    DateTime.fromMillisecondsSinceEpoch(ms),
  _ => null,
};
