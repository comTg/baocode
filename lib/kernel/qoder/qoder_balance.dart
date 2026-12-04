import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../models/model_provider.dart';
import '../../models/model_providers.dart';
import 'qoder_edition.dart';
import 'qoder_models.dart';
import 'qoder_transport.dart' show queryQoderAccount;
import 'qoder_usage_daemon.dart' show QoderAccountData;

/// Qoder's account-level Credits, not local session usage. Buckets are kept
/// separate: an absent remaining amount is not a zero balance.
class QoderBalance {
  const QoderBalance({this.plan, this.addOn, this.organization, this.exceeded});

  final num? plan;
  final num? addOn;
  final num? organization;
  final bool? exceeded;

  static QoderBalance? fromJson(Object? data) {
    if (data is! Map) return null;
    num? remaining(String key) {
      return switch (data[key]) {
        {'remaining': final num value} when value.isFinite => value,
        _ => null,
      };
    }

    final plan = remaining('userQuota');
    final addOn = remaining('addOnQuota');
    // The CLI returns a negative cap and remaining: 0 when the account
    // has no shared package. A configured package can genuinely have 0 left.
    final organization = switch (data['orgResourcePackage']) {
      {'available': false, 'cap': final num cap} when cap < 0 => null,
      _ => remaining('orgResourcePackage'),
    };
    if (plan == null && addOn == null && organization == null) return null;
    final exceeded = data['isQuotaExceeded'];
    return QoderBalance(
      plan: plan,
      addOn: addOn,
      organization: organization,
      exceeded: exceeded is bool ? exceeded : null,
    );
  }
}

class QoderAccountSnapshot {
  const QoderAccountSnapshot({this.balance, this.modelFactors = const {}});

  final QoderBalance? balance;

  /// Qoder's current reference multiplier by native model ID, including
  /// any discount already reflected in the catalog. Not a per-turn price.
  final Map<String, num> modelFactors;

  num? factorFor(ProviderModel model) {
    // The placeholder delegates model selection to the CLI; it has no price.
    if (model.id == QoderModels.automatic.id &&
        model.label == QoderModels.automatic.label) {
      return null;
    }
    return modelFactors[model.id];
  }

  static QoderAccountSnapshot? fromData(QoderAccountData? data) {
    if (data == null) return null;
    final factors = <String, num>{};
    final native = <String, num?>{};
    if (data.models case final List<Object?> models) {
      for (final row in models) {
        if (row case {'priceFactor': final num factor} && final Map raw
            when factor.isFinite && factor >= 0) {
          // Grouped options use `value`, which takes precedence over aliases.
          if (raw['value'] case final String id when id.isNotEmpty) {
            factors[id] = factor;
          }
          if (raw['modelId'] case final String id when id.isNotEmpty) {
            native.update(
              id,
              (known) => known == factor ? known : null,
              ifAbsent: () => factor,
            );
          }
        }
      }
    }
    return QoderAccountSnapshot(
      balance: QoderBalance.fromJson(data.usage),
      modelFactors: Map.unmodifiable({
        for (final entry in native.entries) entry.key: ?entry.value,
        ...factors,
      }),
    );
  }
}

/// Match a picker option exactly. Unlike resolve(), never take another
/// model's reference multiplier when an option no longer exists.
(QoderEdition, ProviderModel)? qoderModelOf(
  ModelProviders providers,
  String? modelRef,
) {
  final ref = parseModelRef(modelRef);
  if (ref == null) return null;
  final provider = providers.provider(ref.provider);
  final model = provider?.model(ref.model);
  if (provider == null || model == null) return null;
  final edition = provider.protocolOf(model).qoderEdition;
  return edition == null ? null : (edition, model);
}

/// One short-lived snapshot per edition, shared by all open conversations.
class QoderBalanceService extends ChangeNotifier {
  QoderBalanceService(this._query, {DateTime Function()? now})
    : _now = now ?? DateTime.now;

  static final current = QoderBalanceService(
    (edition) async =>
        QoderAccountSnapshot.fromData(await queryQoderAccount(edition)),
  );
  static const maxAge = Duration(minutes: 5);

  final Future<QoderAccountSnapshot?> Function(QoderEdition) _query;
  final DateTime Function() _now;
  final _pending = <QoderEdition, Future<void>>{};
  final _snapshots = <QoderEdition, (DateTime, QoderAccountSnapshot?)>{};
  bool _disposed = false;

  QoderAccountSnapshot? snapshot(QoderEdition edition) =>
      _snapshots[edition]?.$2;
  bool loading(QoderEdition edition) => _pending.containsKey(edition);

  Future<void> refresh(
    QoderEdition edition, {
    bool force = false,
    Duration age = maxAge,
  }) {
    if (_disposed) return Future.value();
    if (_pending[edition] case final inFlight?) return inFlight;
    final snapshot = _snapshots[edition];
    if (!force && snapshot != null && _now().difference(snapshot.$1) < age) {
      return Future.value();
    }
    final future = _pending[edition] =
        Future<QoderAccountSnapshot?>.sync(() => _query(edition))
            .then<void>(
              (balance) => _snapshots[edition] = (_now(), balance),
              onError: (Object _, StackTrace _) {
                // Do not keep a possibly different account's balance after failure.
                _snapshots[edition] = (_now(), null);
              },
            )
            .whenComplete(() {
              _pending.remove(edition);
              if (!_disposed) notifyListeners();
            });
    scheduleMicrotask(() {
      if (!_disposed && _pending[edition] == future) notifyListeners();
    });
    return future;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
