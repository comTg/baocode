import 'dart:async';
import 'dart:convert';
import 'dart:math';

import '../secret_store.dart';
import 'model_plugin_transport.dart';
import 'plugin_account_coordination.dart';

export 'plugin_account_coordination.dart';

const pluginAccountRecordVersion = 1;
const pluginAccountPatRecordVersion = 2;
const pluginAccountMaxRecordBytes = 64 * 1024;
const pluginAccountDefaultLoginTimeout = Duration(minutes: 15);
const pluginAccountDefaultRefreshTimeout = Duration(seconds: 30);

enum PluginAccountStatus {
  disconnected,
  disconnecting,
  authorizing,
  connected,
  needsRelogin,
  cleanupFailed,
}

enum PluginAccountFailure {
  invalidCredential,
  siteMismatch,
  invalidStoredRecord,
  sessionExpired,
  cancelled,
  timeout,
  authFailed,
  identityMismatch,
  writeFailed,
  readFailed,
  deleteFailed,
  alreadyAuthorizing,
  busy,
  closed,
  coordinationFailed,
  pendingRotation,
  stale,
  refreshFailed,
  refreshUnavailable,
}

/// Sanitized account state without tokens, identifiers or machine data.
class PluginAccountSnapshot {
  const PluginAccountSnapshot({
    required this.site,
    required this.status,
    required this.modelsSynced,
    required this.expiresAtMillis,
    required this.failure,
  });

  final ModelPluginSite site;
  final PluginAccountStatus status;

  /// Always false in this stage: model catalog sync is a later step.
  final bool modelsSynced;

  final int? expiresAtMillis;
  final PluginAccountFailure? failure;

  @override
  String toString() =>
      'PluginAccountSnapshot(site: ${site.wireName}, status: $status, '
      'modelsSynced: $modelsSynced, failure: $failure)';
}

/// The reviewed result of a login. Refresh tokens are null when the site
/// granted no refresh capability.
class PluginLoginCredential {
  const PluginLoginCredential({
    required this.site,
    required this.uid,
    required this.machineId,
    required this.expiresAtMillis,
    required this.deviceToken,
    required this.deviceRefresh,
    required this.chatToken,
    required this.chatRefresh,
    required this.deviceChat,
    this.patAuth = false,
  });

  final ModelPluginSite site;
  final String uid;
  final String machineId;
  final int expiresAtMillis;
  final String deviceToken;
  final String? deviceRefresh;
  final String chatToken;
  final String? chatRefresh;
  final bool deviceChat;

  /// True only for the PAT-based community plugin login mode.
  final bool patAuth;

  @override
  String toString() => 'PluginLoginCredential(redacted)';
}

/// Cancellation signal handed to a login adapter. Cancellation never waits
/// for the adapter to acknowledge it.
class PluginLoginCancellation {
  PluginLoginCancellation._();

  final Completer<void> _cancelled = Completer<void>();

  bool get isCancelled => _cancelled.isCompleted;

  Future<void> get whenCancelled => _cancelled.future;

  void _cancel() {
    if (!_cancelled.isCompleted) {
      _cancelled.complete();
    }
  }
}

/// Injectable login adapter. This file performs no network or browser calls.
abstract interface class PluginAccountLoginAdapter {
  Future<PluginLoginCredential> authorize({
    required ModelPluginSite site,
    required PluginLoginCancellation cancellation,
  });
}

/// Marker for a login adapter error meaning the local user explicitly
/// cancelled the login, so the manager reports [PluginAccountFailure.cancelled]
/// instead of [PluginAccountFailure.authFailed].
abstract interface class PluginAccountLoginCancelled implements Exception {}

/// Sanitized input for an injected refresh adapter. It never appears in
/// snapshots or coordination metadata.
class PluginAccountRefreshRequest {
  const PluginAccountRefreshRequest({
    required this.site,
    required this.uid,
    required this.machineId,
    required this.expiresAtMillis,
    required this.deviceToken,
    required this.deviceRefresh,
    required this.chatToken,
    required this.chatRefresh,
    required this.deviceChat,
    this.patAuth = false,
  });

  final ModelPluginSite site;
  final String uid;
  final String machineId;
  final int expiresAtMillis;
  final String deviceToken;
  final String? deviceRefresh;
  final String chatToken;
  final String? chatRefresh;
  final bool deviceChat;

  /// True only for the PAT-based community plugin login mode.
  final bool patAuth;

  @override
  String toString() => 'PluginAccountRefreshRequest(redacted)';
}

/// Injectable simulated token refresh. This file performs no network calls
/// and never replays an old refresh after an uncertain outcome.
abstract interface class PluginAccountRefreshAdapter {
  Future<PluginLoginCredential> refresh(PluginAccountRefreshRequest request);
}

/// In-process account state for both community plugin sites. A [SecretStore]
/// and shared cross-process [PluginAccountCoordination] must be injected
/// explicitly. Use [PluginAccountManager.uncoordinated] only for injected
/// in-memory tests.
class PluginAccountManager {
  factory PluginAccountManager({
    required SecretStore secretStore,
    required PluginAccountLoginAdapter loginAdapter,
    required PluginAccountCoordination coordination,
    PluginAccountRefreshAdapter? refreshAdapter,
    DateTime Function()? now,
    Duration loginTimeout = pluginAccountDefaultLoginTimeout,
    Duration refreshTimeout = pluginAccountDefaultRefreshTimeout,
  }) => PluginAccountManager._(
    secretStore,
    loginAdapter,
    coordination,
    refreshAdapter,
    now: now,
    loginTimeout: loginTimeout,
    refreshTimeout: refreshTimeout,
  );

  /// Unsafe for real use: has no cross-process or cross-window coordination.
  factory PluginAccountManager.uncoordinated({
    required SecretStore secretStore,
    required PluginAccountLoginAdapter loginAdapter,
    PluginAccountRefreshAdapter? refreshAdapter,
    DateTime Function()? now,
    Duration loginTimeout = pluginAccountDefaultLoginTimeout,
    Duration refreshTimeout = pluginAccountDefaultRefreshTimeout,
  }) => PluginAccountManager._(
    secretStore,
    loginAdapter,
    null,
    refreshAdapter,
    now: now,
    loginTimeout: loginTimeout,
    refreshTimeout: refreshTimeout,
  );

  PluginAccountManager._(
    this._secretStore,
    this._loginAdapter,
    this._coordination,
    this._refreshAdapter, {
    required DateTime Function()? now,
    required Duration loginTimeout,
    required Duration refreshTimeout,
  }) : _now = now ?? DateTime.now,
       _loginTimeout = loginTimeout,
       _refreshTimeout = refreshTimeout {
    if (loginTimeout <= Duration.zero) {
      throw ArgumentError.value(
        loginTimeout,
        'loginTimeout',
        'must be positive',
      );
    }
    if (refreshTimeout <= Duration.zero) {
      throw ArgumentError.value(
        refreshTimeout,
        'refreshTimeout',
        'must be positive',
      );
    }
  }

  static final Map<String, _RefreshOperation> _activeRefreshes =
      <String, _RefreshOperation>{};

  final SecretStore _secretStore;
  final PluginAccountLoginAdapter _loginAdapter;
  final PluginAccountCoordination? _coordination;
  final PluginAccountRefreshAdapter? _refreshAdapter;
  final DateTime Function() _now;
  final Duration _loginTimeout;
  final Duration _refreshTimeout;

  final Map<ModelPluginSite, _SiteState> _sites = {
    for (final site in ModelPluginSite.values) site: _SiteState(site),
  };
  final Random _random = Random.secure();
  bool _closed = false;

  PluginAccountSnapshot snapshot(ModelPluginSite site) => _snapshot(site);

  Future<Map<ModelPluginSite, PluginAccountSnapshot>> restoreAll() async {
    final entries = await Future.wait([
      for (final site in ModelPluginSite.values)
        restore(site).then((value) => MapEntry(site, value)),
    ]);
    return <ModelPluginSite, PluginAccountSnapshot>{
      for (final entry in entries) entry.key: entry.value,
    };
  }

  Future<PluginAccountSnapshot> restore(ModelPluginSite site) {
    if (_closed) {
      return Future.value(
        _snapshot(site, failureOverride: PluginAccountFailure.closed),
      );
    }
    final state = _sites[site]!;
    return _serialize(state, () async {
      if (_closed) {
        return _snapshot(site, failureOverride: PluginAccountFailure.closed);
      }
      if (state.cleanupPending) {
        state.failure = PluginAccountFailure.deleteFailed;
        return _snapshot(site);
      }
      try {
        return await _withSiteLock(state, (session) async {
          if (_closed) {
            return _snapshot(
              site,
              failureOverride: PluginAccountFailure.closed,
            );
          }
          final meta = await session.readMetadata();
          if (meta != null && meta.disconnected) {
            await _clearDisconnectedLocked(state, session, meta);
            if (_closed) {
              return _snapshot(
                site,
                failureOverride: PluginAccountFailure.closed,
              );
            }
            return _snapshot(site);
          }
          if (meta != null && meta.pendingRotation) {
            _markRotationPending(
              state,
              PluginAccountFailure.pendingRotation,
              clearObserved: true,
            );
            return _snapshot(site);
          }
          state.rotationPending = false;
          final read = await _readSecret(site);
          if (_closed) {
            return _snapshot(
              site,
              failureOverride: PluginAccountFailure.closed,
            );
          }
          if (read.failed) {
            state.failure = PluginAccountFailure.readFailed;
            return _snapshot(site);
          }
          final raw = read.raw;
          if (raw == null) {
            _setStoredAbsent(state);
          } else {
            _applyStoredRaw(state, raw, revision: meta?.revision);
          }
          return _snapshot(site);
        });
      } on PluginAccountCoordinationException {
        state.record = null;
        state.storedInvalid = false;
        state.cleanupPending = false;
        state.rotationPending = false;
        state.failure = PluginAccountFailure.coordinationFailed;
        return _snapshot(site);
      }
    });
  }

  Future<PluginAccountSnapshot> login(ModelPluginSite site) {
    if (_closed) {
      return Future.value(
        _snapshot(site, failureOverride: PluginAccountFailure.closed),
      );
    }
    final state = _sites[site]!;
    if (state.disconnecting) {
      return Future.value(
        _snapshot(site, failureOverride: PluginAccountFailure.busy),
      );
    }
    if (state.cleanupPending) {
      state.failure = PluginAccountFailure.deleteFailed;
      return Future.value(_snapshot(site));
    }
    if (state.storedInvalid) {
      state.failure = PluginAccountFailure.invalidStoredRecord;
      return Future.value(_snapshot(site));
    }
    if (state.attempt != null) {
      return Future.value(
        _snapshot(
          site,
          failureOverride: PluginAccountFailure.alreadyAuthorizing,
        ),
      );
    }
    final attempt = _Attempt();
    state.attempt = attempt;
    state.failure = null;
    attempt.timer = Timer(_loginTimeout, () {
      _abortAttempt(state, attempt, PluginAccountFailure.timeout);
    });
    unawaited(
      _serialize<void>(state, () async {
        await _startAttempt(state, attempt);
      }),
    );
    return attempt.done.future;
  }

  Future<PluginAccountSnapshot> cancel(ModelPluginSite site) {
    if (_closed) {
      return Future.value(
        _snapshot(site, failureOverride: PluginAccountFailure.closed),
      );
    }
    final state = _sites[site]!;
    final attempt = state.attempt;
    if (attempt == null) {
      return Future.value(_snapshot(site));
    }
    if (attempt.writeStarted) {
      return attempt.done.future;
    }
    _abortAttempt(state, attempt, PluginAccountFailure.cancelled);
    return Future.value(_snapshot(site));
  }

  Future<PluginAccountSnapshot> disconnect(ModelPluginSite site) {
    if (_closed) {
      return Future.value(
        _snapshot(site, failureOverride: PluginAccountFailure.closed),
      );
    }
    final state = _sites[site]!;
    final inProgress = state.disconnectFuture;
    if (inProgress != null) {
      return inProgress;
    }
    final attempt = state.attempt;
    if (attempt != null) {
      _detachForCleanup(state, attempt);
    }
    final refresh = state.refresh;
    if (refresh != null) {
      _detachRefresh(state, refresh);
    }
    state.disconnecting = true;
    state.failure = null;
    final future = _serialize(
      state,
      () => _deleteAndReset(
        state,
        attempt,
        refresh,
        PluginAccountFailure.cancelled,
      ),
    );
    state.disconnectFuture = future;
    return future;
  }

  /// Refreshes the locally observed account only. Without a restored or
  /// committed local identity this fails with
  /// [PluginAccountFailure.refreshUnavailable] without invoking the adapter
  /// or writing metadata. A newer local identity or token version is reread
  /// instead of rotated.
  Future<PluginAccountSnapshot> refresh(ModelPluginSite site) {
    if (_closed) {
      return Future.value(
        _snapshot(site, failureOverride: PluginAccountFailure.closed),
      );
    }
    final state = _sites[site]!;
    if (state.disconnecting) {
      return Future.value(
        _snapshot(site, failureOverride: PluginAccountFailure.busy),
      );
    }
    if (state.cleanupPending) {
      state.failure = PluginAccountFailure.deleteFailed;
      return Future.value(_snapshot(site));
    }
    if (state.attempt != null) {
      return Future.value(
        _snapshot(site, failureOverride: PluginAccountFailure.busy),
      );
    }
    final adapter = _refreshAdapter;
    if (adapter == null) {
      return Future.value(
        _snapshot(
          site,
          failureOverride: PluginAccountFailure.refreshUnavailable,
        ),
      );
    }
    final existing = state.refresh;
    if (existing != null) {
      return existing.done.future;
    }
    final operation = _RefreshOperation();
    state.refresh = operation;
    unawaited(_runRefresh(state, operation, adapter));
    return operation.done.future;
  }

  Future<void> close() async {
    if (!_closed) {
      _closed = true;
      for (final state in _sites.values) {
        final attempt = state.attempt;
        if (attempt != null && !attempt.writeStarted) {
          _abortAttempt(state, attempt, PluginAccountFailure.closed);
        }
        final refresh = state.refresh;
        if (refresh != null && !refresh.writeStarted) {
          _abortRefresh(state, refresh, PluginAccountFailure.closed);
        }
      }
    }
    await Future.wait([for (final state in _sites.values) state.tail]);
  }

  int get _nowMillis => _now().millisecondsSinceEpoch;

  Future<T> _serialize<T>(_SiteState state, Future<T> Function() action) {
    final result = state.tail.then((_) => action());
    state.tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<T> _withSiteLock<T>(
    _SiteState state,
    Future<T> Function(_CoordinationSession session) action,
  ) {
    final coordination = _coordination;
    if (coordination == null) {
      return Future<T>.sync(
        () => action(_CoordinationSession.memory(state, _newRevision)),
      );
    }
    return coordination.withSiteLock(
      state.site,
      (lock) => action(_CoordinationSession.file(lock)),
    );
  }

  Future<PluginAccountMetadata> _ensureMetadata(
    _CoordinationSession session,
  ) async {
    final existing = await session.readMetadata();
    if (existing != null) {
      return existing;
    }
    final created = _nextMetadata(
      session,
      null,
      pendingRotation: false,
      disconnected: false,
    );
    await session.writeMetadata(created);
    return created;
  }

  String _nextRevision(
    _CoordinationSession session,
    PluginAccountMetadata current,
  ) {
    var next = session.newRevision();
    while (next == current.revision) {
      next = session.newRevision();
    }
    return next;
  }

  PluginAccountMetadata _nextMetadata(
    _CoordinationSession session,
    PluginAccountMetadata? current, {
    required bool pendingRotation,
    required bool disconnected,
  }) => PluginAccountMetadata(
    revision: current == null
        ? session.newRevision()
        : _nextRevision(session, current),
    pendingRotation: pendingRotation,
    disconnected: disconnected,
  );

  Future<PluginAccountMetadata?> _clearDisconnectedLocked(
    _SiteState state,
    _CoordinationSession session,
    PluginAccountMetadata meta,
  ) async {
    final read = await _readSecret(state.site);
    if (_closed) {
      return null;
    }
    if (read.failed || read.raw != null) {
      _markCleanupFailed(state);
      return null;
    }
    final cleared = _nextMetadata(
      session,
      meta,
      pendingRotation: false,
      disconnected: false,
    );
    await session.writeMetadata(cleared);
    _setStoredAbsent(state);
    return cleared;
  }

  Future<_SecretRead> _readSecret(ModelPluginSite site) async {
    try {
      return _SecretRead(await _secretStore.read(site.wireName), false);
    } on Object {
      return const _SecretRead(null, true);
    }
  }

  void _markRotationPending(
    _SiteState state,
    PluginAccountFailure failure, {
    bool clearObserved = false,
  }) {
    state.record = null;
    state.storedInvalid = false;
    state.cleanupPending = false;
    state.rotationPending = true;
    if (clearObserved) {
      state.observed = null;
    }
    state.failure = failure;
  }

  void _markCleanupFailed(_SiteState state) {
    state.record = null;
    state.storedInvalid = false;
    state.cleanupPending = true;
    state.rotationPending = false;
    state.observed = null;
    state.failure = PluginAccountFailure.deleteFailed;
  }

  void _setStoredAbsent(_SiteState state) {
    state.record = null;
    state.storedInvalid = false;
    state.cleanupPending = false;
    state.rotationPending = false;
    state.observed = null;
    state.failure = null;
  }

  void _setHealthyRecord(
    _SiteState state,
    _AccountRecord record, {
    required String? revision,
  }) {
    state.record = record;
    state.storedInvalid = false;
    state.cleanupPending = false;
    state.rotationPending = false;
    state.observed = _ObservedAccount(record, revision);
    state.failure = record.expiresAtMillis <= _nowMillis
        ? PluginAccountFailure.sessionExpired
        : null;
  }

  void _setInvalidStoredRecord(_SiteState state) {
    state.record = null;
    state.storedInvalid = true;
    state.cleanupPending = false;
    state.rotationPending = false;
    state.observed = null;
    state.failure = PluginAccountFailure.invalidStoredRecord;
  }

  void _applyStoredRaw(
    _SiteState state,
    String raw, {
    required String? revision,
  }) {
    final record = _AccountRecord.decode(raw, state.site);
    if (record == null) {
      _setInvalidStoredRecord(state);
    } else {
      _setHealthyRecord(state, record, revision: revision);
    }
  }

  _AccountRecord _recordFromCredential(
    ModelPluginSite site,
    PluginLoginCredential credential,
    String localId,
  ) => _AccountRecord(
    site: site,
    localId: localId,
    uid: credential.uid,
    machineId: credential.machineId,
    expiresAtMillis: credential.expiresAtMillis,
    deviceToken: credential.deviceToken,
    deviceRefresh: credential.deviceRefresh,
    chatToken: credential.chatToken,
    chatRefresh: credential.chatRefresh,
    deviceChat: credential.deviceChat,
    patAuth: credential.patAuth,
  );

  String? _encodeRecord(_AccountRecord record) {
    final encoded = record.encode();
    return utf8.encode(encoded).length > pluginAccountMaxRecordBytes
        ? null
        : encoded;
  }

  bool _isActive(_SiteState state, _Attempt attempt) =>
      state.attempt == attempt;

  Future<void> _startAttempt(_SiteState state, _Attempt attempt) async {
    if (!_isActive(state, attempt)) {
      return;
    }
    String? entryRevision;
    var cleanupBlocked = false;
    var coordinationFailed = false;
    try {
      await _withSiteLock(state, (session) async {
        if (!_isActive(state, attempt)) {
          return;
        }
        var meta = await _ensureMetadata(session);
        if (meta.disconnected) {
          final cleared = await _clearDisconnectedLocked(state, session, meta);
          if (!_isActive(state, attempt)) {
            return;
          }
          if (cleared == null) {
            if (!_closed) {
              cleanupBlocked = true;
            }
            return;
          }
          meta = cleared;
        }
        if (!_isActive(state, attempt)) {
          return;
        }
        if (meta.pendingRotation) {
          state.rotationPending = true;
          state.record = null;
          state.storedInvalid = false;
        } else {
          state.rotationPending = false;
        }
        entryRevision = meta.revision;
      });
    } on PluginAccountCoordinationException {
      coordinationFailed = true;
    }
    if (!_isActive(state, attempt)) {
      return;
    }
    if (coordinationFailed) {
      _failAttempt(state, attempt, PluginAccountFailure.coordinationFailed);
      return;
    }
    if (cleanupBlocked) {
      _failAttempt(state, attempt, PluginAccountFailure.deleteFailed);
      return;
    }
    if (entryRevision == null) {
      _failAttempt(state, attempt, PluginAccountFailure.coordinationFailed);
      return;
    }
    attempt.revision = entryRevision;
    Future<PluginLoginCredential>.sync(
      () => _loginAdapter.authorize(
        site: state.site,
        cancellation: attempt.cancellation,
      ),
    ).then(
      (credential) {
        if (!_isActive(state, attempt)) {
          return;
        }
        unawaited(
          _serialize<void>(state, () async {
            await _commitCredential(state, attempt, credential);
          }),
        );
      },
      onError: (Object error, StackTrace _) {
        if (!_isActive(state, attempt)) {
          return;
        }
        final failure = error is PluginAccountLoginCancelled
            ? PluginAccountFailure.cancelled
            : PluginAccountFailure.authFailed;
        unawaited(
          _serialize<void>(state, () async {
            _failAttempt(state, attempt, failure);
          }),
        );
      },
    );
  }

  bool _abortAttempt(
    _SiteState state,
    _Attempt attempt,
    PluginAccountFailure failure,
  ) {
    if (!_isActive(state, attempt) || attempt.writeStarted) {
      return false;
    }
    state.attempt = null;
    attempt.timer?.cancel();
    attempt.timer = null;
    attempt.cancellation._cancel();
    if (!state.cleanupPending) {
      state.failure = failure;
    }
    if (!attempt.done.isCompleted) {
      attempt.done.complete(_snapshot(state.site, failureOverride: failure));
    }
    return true;
  }

  bool _detachForCleanup(_SiteState state, _Attempt attempt) {
    if (!_isActive(state, attempt)) {
      return false;
    }
    state.attempt = null;
    attempt.timer?.cancel();
    attempt.timer = null;
    attempt.cancellation._cancel();
    return true;
  }

  void _detachRefresh(_SiteState state, _RefreshOperation refresh) {
    if (state.refresh != refresh) {
      return;
    }
    refresh.timer?.cancel();
    refresh.timer = null;
    _unregisterRefresh(state, refresh);
    state.refresh = null;
  }

  Future<PluginAccountSnapshot> _deleteAndReset(
    _SiteState state,
    _Attempt? attempt,
    _RefreshOperation? refresh,
    PluginAccountFailure abortFailure,
  ) async {
    var deleted = false;
    var cleared = false;
    var coordinationBlocked = false;
    PluginAccountFailure? identityRejection;
    try {
      await _withSiteLock(state, (session) async {
        final binding = state.observed;
        if (binding != null) {
          final read = await _readSecret(state.site);
          if (read.failed) {
            identityRejection = PluginAccountFailure.readFailed;
            return;
          }
          final raw = read.raw;
          if (raw != null) {
            final stored = _AccountRecord.decode(raw, state.site);
            if (stored != null &&
                (stored.localId != binding.localId ||
                    stored.uid != binding.uid)) {
              identityRejection = PluginAccountFailure.stale;
              return;
            }
          }
        }
        final meta = await _ensureMetadata(session);
        final invalidated = _nextMetadata(
          session,
          meta,
          pendingRotation: false,
          disconnected: true,
        );
        await session.writeMetadata(invalidated);
        try {
          await _secretStore.delete(state.site.wireName);
          deleted = true;
        } on Object {
          deleted = false;
        }
        if (deleted) {
          final clearedMeta = _nextMetadata(
            session,
            invalidated,
            pendingRotation: false,
            disconnected: false,
          );
          try {
            await session.writeMetadata(clearedMeta);
            cleared = true;
          } on PluginAccountCoordinationException {
            cleared = false;
          }
        }
      });
    } on PluginAccountCoordinationException {
      coordinationBlocked = true;
    }
    state.disconnecting = false;
    state.disconnectFuture = null;
    if (identityRejection != null) {
      state.failure = identityRejection;
    } else if (coordinationBlocked || !deleted || !cleared) {
      _markCleanupFailed(state);
    } else {
      _setStoredAbsent(state);
    }
    if (attempt != null && !attempt.done.isCompleted) {
      attempt.done.complete(
        _snapshot(state.site, failureOverride: abortFailure),
      );
    }
    if (refresh != null && !refresh.done.isCompleted) {
      refresh.done.complete(
        _snapshot(state.site, failureOverride: abortFailure),
      );
    }
    return _snapshot(state.site, failureOverride: identityRejection);
  }

  void _failAttempt(
    _SiteState state,
    _Attempt attempt,
    PluginAccountFailure failure,
  ) {
    if (!_isActive(state, attempt)) {
      return;
    }
    state.attempt = null;
    attempt.timer?.cancel();
    attempt.timer = null;
    if (!state.cleanupPending) {
      state.failure = failure;
    }
    if (!attempt.done.isCompleted) {
      attempt.done.complete(_snapshot(state.site, failureOverride: failure));
    }
  }

  Future<void> _commitCredential(
    _SiteState state,
    _Attempt attempt,
    PluginLoginCredential credential,
  ) async {
    if (!_isActive(state, attempt) || attempt.writeStarted) {
      return;
    }
    if (state.cleanupPending) {
      _failAttempt(state, attempt, PluginAccountFailure.deleteFailed);
      return;
    }
    if (state.storedInvalid) {
      _failAttempt(state, attempt, PluginAccountFailure.invalidStoredRecord);
      return;
    }
    final validation = validatePluginLoginCredential(
      state.site,
      credential,
      _nowMillis,
    );
    if (validation != null) {
      _failAttempt(state, attempt, validation);
      return;
    }
    var coordinationFailed = false;
    try {
      await _withSiteLock(state, (session) async {
        if (!_isActive(state, attempt) || attempt.writeStarted) {
          return;
        }
        final current = await session.readMetadata();
        if (current == null || current.revision != attempt.revision) {
          _failAttempt(state, attempt, PluginAccountFailure.stale);
          return;
        }
        if (current.disconnected) {
          _markCleanupFailed(state);
          _failAttempt(state, attempt, PluginAccountFailure.deleteFailed);
          return;
        }
        if (state.cleanupPending) {
          _failAttempt(state, attempt, PluginAccountFailure.deleteFailed);
          return;
        }
        if (state.storedInvalid) {
          _failAttempt(
            state,
            attempt,
            PluginAccountFailure.invalidStoredRecord,
          );
          return;
        }
        final read = await _readSecret(state.site);
        if (!_isActive(state, attempt)) {
          return;
        }
        if (read.failed) {
          _failAttempt(state, attempt, PluginAccountFailure.readFailed);
          return;
        }
        final raw = read.raw;
        _AccountRecord? stored;
        if (raw == null) {
          state.record = null;
          state.storedInvalid = false;
        } else {
          stored = _AccountRecord.decode(raw, state.site);
          if (stored == null) {
            state.record = null;
            state.storedInvalid = true;
            _failAttempt(
              state,
              attempt,
              PluginAccountFailure.invalidStoredRecord,
            );
            return;
          }
          state.record = stored;
          state.storedInvalid = false;
          if (stored.uid != credential.uid) {
            _failAttempt(state, attempt, PluginAccountFailure.identityMismatch);
            return;
          }
        }
        final record = _recordFromCredential(
          state.site,
          credential,
          stored?.localId ?? _newLocalId(),
        );
        final encoded = _encodeRecord(record);
        if (encoded == null) {
          _failAttempt(state, attempt, PluginAccountFailure.invalidCredential);
          return;
        }
        if (!_isActive(state, attempt)) {
          return;
        }
        attempt.writeStarted = true;
        attempt.timer?.cancel();
        attempt.timer = null;
        final pendingRotation = current.pendingRotation;
        final updatedMeta = _nextMetadata(
          session,
          current,
          pendingRotation: false,
          disconnected: false,
        );
        if (!pendingRotation) {
          await session.writeMetadata(updatedMeta);
          try {
            await _secretStore.write(state.site.wireName, encoded);
          } on Object {
            if (_isActive(state, attempt)) {
              _failAttempt(state, attempt, PluginAccountFailure.writeFailed);
            }
            return;
          }
          if (!_isActive(state, attempt)) {
            return;
          }
        } else {
          try {
            await _secretStore.write(state.site.wireName, encoded);
          } on Object {
            if (_isActive(state, attempt)) {
              _markRotationPending(state, PluginAccountFailure.writeFailed);
              _failAttempt(state, attempt, PluginAccountFailure.writeFailed);
            }
            return;
          }
          if (!_isActive(state, attempt)) {
            return;
          }
          try {
            await session.writeMetadata(updatedMeta);
          } on PluginAccountCoordinationException {
            if (_isActive(state, attempt)) {
              _markRotationPending(
                state,
                PluginAccountFailure.coordinationFailed,
              );
              _failAttempt(
                state,
                attempt,
                PluginAccountFailure.coordinationFailed,
              );
            }
            return;
          }
          if (!_isActive(state, attempt)) {
            return;
          }
        }
        _setHealthyRecord(state, record, revision: updatedMeta.revision);
        state.attempt = null;
        if (!attempt.done.isCompleted) {
          attempt.done.complete(_snapshot(state.site));
        }
      });
    } on PluginAccountCoordinationException {
      coordinationFailed = true;
    }
    if (_isActive(state, attempt) && coordinationFailed) {
      _failAttempt(state, attempt, PluginAccountFailure.coordinationFailed);
    }
  }

  Future<void> _runRefresh(
    _SiteState state,
    _RefreshOperation op,
    PluginAccountRefreshAdapter adapter,
  ) async {
    Future<PluginAccountSnapshot>? joinFuture;
    PluginAccountRefreshRequest? request;
    var coordinationFailed = false;
    try {
      await _serialize(state, () async {
        if (!_isRefreshActive(state, op)) {
          return;
        }
        if (_closed) {
          _completeRefresh(
            state,
            op,
            failureOverride: PluginAccountFailure.closed,
          );
          return;
        }
        if (state.disconnecting) {
          _completeRefresh(
            state,
            op,
            failureOverride: PluginAccountFailure.busy,
          );
          return;
        }
        if (state.cleanupPending) {
          state.failure = PluginAccountFailure.deleteFailed;
          _completeRefresh(state, op);
          return;
        }
        if (state.attempt != null) {
          _completeRefresh(
            state,
            op,
            failureOverride: PluginAccountFailure.busy,
          );
          return;
        }
        await _withSiteLock(state, (session) async {
          if (!_isRefreshActive(state, op)) {
            return;
          }
          final meta = await session.readMetadata();
          if (!_isRefreshActive(state, op)) {
            return;
          }
          if (meta != null && meta.pendingRotation) {
            final activeOp = _activeRefreshForRevision(state, meta.revision);
            if (activeOp != null) {
              joinFuture = activeOp.done.future;
              return;
            }
            _markRotationPending(
              state,
              PluginAccountFailure.pendingRotation,
              clearObserved: false,
            );
            _completeRefresh(state, op);
            return;
          }
          if (meta != null && meta.disconnected) {
            await _reloadForRefreshLocked(state, session, meta);
            _completeRefresh(state, op);
            return;
          }
          final binding = state.observed;
          if (binding == null) {
            state.failure = PluginAccountFailure.refreshUnavailable;
            _completeRefresh(state, op);
            return;
          }
          final read = await _readSecret(state.site);
          if (!_isRefreshActive(state, op)) {
            return;
          }
          if (read.failed) {
            state.failure = PluginAccountFailure.readFailed;
            _completeRefresh(state, op);
            return;
          }
          final raw = read.raw;
          if (raw == null) {
            _setStoredAbsent(state);
            _completeRefresh(state, op);
            return;
          }
          final stored = _AccountRecord.decode(raw, state.site);
          if (stored == null) {
            _setInvalidStoredRecord(state);
            _completeRefresh(state, op);
            return;
          }
          if (stored.localId != binding.localId || stored.uid != binding.uid) {
            state.failure = PluginAccountFailure.stale;
            _completeRefresh(state, op);
            return;
          }
          if (!binding.matchesGeneration(meta?.revision, stored)) {
            _setHealthyRecord(state, stored, revision: meta?.revision);
            _completeRefresh(state, op);
            return;
          }
          if (stored.deviceRefresh == null && stored.chatRefresh == null) {
            _setHealthyRecord(state, stored, revision: meta?.revision);
            _completeRefresh(
              state,
              op,
              failureOverride: PluginAccountFailure.refreshUnavailable,
            );
            return;
          }
          final pendingMeta = _nextMetadata(
            session,
            meta,
            pendingRotation: true,
            disconnected: false,
          );
          await session.writeMetadata(pendingMeta);
          if (!_isRefreshActive(state, op)) {
            return;
          }
          _setHealthyRecord(state, stored, revision: meta?.revision);
          op.rotationRevision = pendingMeta.revision;
          op.expectedUid = stored.uid;
          op.expectedLocalId = stored.localId;
          op.expectedVersion = _RecordVersion(stored);
          _registerRefresh(state, op);
          request = PluginAccountRefreshRequest(
            site: state.site,
            uid: stored.uid,
            machineId: stored.machineId,
            expiresAtMillis: stored.expiresAtMillis,
            deviceToken: stored.deviceToken,
            deviceRefresh: stored.deviceRefresh,
            chatToken: stored.chatToken,
            chatRefresh: stored.chatRefresh,
            deviceChat: stored.deviceChat,
            patAuth: stored.patAuth,
          );
        });
      });
    } on PluginAccountCoordinationException {
      coordinationFailed = true;
    } on Object {
      coordinationFailed = true;
    }
    if (op.done.isCompleted) {
      return;
    }
    if (coordinationFailed) {
      if (_isRefreshActive(state, op)) {
        if (op.rotationRevision != null) {
          _markRotationPending(state, PluginAccountFailure.coordinationFailed);
          _completeRefresh(state, op);
        } else {
          state.failure = PluginAccountFailure.coordinationFailed;
          _completeRefresh(
            state,
            op,
            failureOverride: PluginAccountFailure.coordinationFailed,
          );
        }
      }
      return;
    }
    if (joinFuture != null) {
      try {
        await joinFuture;
      } on Object {
        // The owning refresh reports its own outcome.
      }
      if (!_isRefreshActive(state, op)) {
        return;
      }
      if (_closed) {
        _completeRefresh(
          state,
          op,
          failureOverride: PluginAccountFailure.closed,
        );
        return;
      }
      final snapshot = await restore(state.site);
      if (!_isRefreshActive(state, op)) {
        return;
      }
      _completeRefresh(state, op, snapshot: snapshot);
      return;
    }
    final refreshRequest = request;
    if (refreshRequest == null) {
      if (_isRefreshActive(state, op)) {
        state.failure = PluginAccountFailure.coordinationFailed;
        _completeRefresh(
          state,
          op,
          failureOverride: PluginAccountFailure.coordinationFailed,
        );
      }
      return;
    }
    _startRefreshCallback(state, op, adapter, refreshRequest);
  }

  void _startRefreshCallback(
    _SiteState state,
    _RefreshOperation op,
    PluginAccountRefreshAdapter adapter,
    PluginAccountRefreshRequest request,
  ) {
    if (!_isRefreshActive(state, op)) {
      return;
    }
    op.timer = Timer(_refreshTimeout, () {
      if (!_isRefreshActive(state, op) || op.writeStarted) {
        return;
      }
      unawaited(
        _serialize(state, () async {
          if (!_isRefreshActive(state, op) || op.writeStarted) {
            return;
          }
          _markRotationPending(state, PluginAccountFailure.timeout);
          _completeRefresh(state, op);
        }),
      );
    });
    Future<PluginLoginCredential>.sync(() => adapter.refresh(request)).then(
      (credential) {
        if (!_isRefreshActive(state, op)) {
          return;
        }
        op.timer?.cancel();
        op.timer = null;
        unawaited(
          _serialize(state, () async {
            await _commitRefresh(state, op, credential);
          }),
        );
      },
      onError: (Object _, StackTrace _) {
        if (!_isRefreshActive(state, op)) {
          return;
        }
        op.timer?.cancel();
        op.timer = null;
        unawaited(
          _serialize(state, () async {
            if (!_isRefreshActive(state, op)) {
              return;
            }
            _markRotationPending(state, PluginAccountFailure.refreshFailed);
            _completeRefresh(state, op);
          }),
        );
      },
    );
  }

  Future<void> _commitRefresh(
    _SiteState state,
    _RefreshOperation op,
    PluginLoginCredential credential,
  ) async {
    if (!_isRefreshActive(state, op)) {
      return;
    }
    var coordinationFailed = false;
    try {
      await _withSiteLock(state, (session) async {
        if (!_isRefreshActive(state, op)) {
          return;
        }
        final meta = await session.readMetadata();
        if (!_isRefreshActive(state, op)) {
          return;
        }
        if (meta == null) {
          state.record = null;
          state.storedInvalid = false;
          state.cleanupPending = false;
          state.rotationPending = false;
          state.failure = PluginAccountFailure.stale;
          _completeRefresh(state, op);
          return;
        }
        if (meta.revision != op.rotationRevision ||
            !meta.pendingRotation ||
            meta.disconnected) {
          if (meta.pendingRotation && meta.revision != op.rotationRevision) {
            _markRotationPending(state, PluginAccountFailure.pendingRotation);
            _completeRefresh(state, op);
            return;
          }
          await _reloadForRefreshLocked(
            state,
            session,
            meta,
            expectedLocalId: op.expectedLocalId,
            expectedUid: op.expectedUid,
          );
          if (!state.cleanupPending &&
              !state.storedInvalid &&
              !state.rotationPending) {
            state.failure = PluginAccountFailure.stale;
          } else {
            state.failure ??= PluginAccountFailure.stale;
          }
          _completeRefresh(state, op);
          return;
        }
        final read = await _readSecret(state.site);
        if (!_isRefreshActive(state, op)) {
          return;
        }
        if (read.failed) {
          _markRotationPending(state, PluginAccountFailure.readFailed);
          _completeRefresh(state, op);
          return;
        }
        final raw = read.raw;
        final stored = raw == null
            ? null
            : _AccountRecord.decode(raw, state.site);
        if (raw == null || stored == null) {
          _markRotationPending(
            state,
            raw == null
                ? PluginAccountFailure.pendingRotation
                : PluginAccountFailure.invalidStoredRecord,
          );
          if (raw != null) {
            state.storedInvalid = true;
          }
          _completeRefresh(state, op);
          return;
        }
        if (stored.uid != op.expectedUid ||
            stored.localId != op.expectedLocalId) {
          _markRotationPending(state, PluginAccountFailure.identityMismatch);
          _completeRefresh(state, op);
          return;
        }
        final expectedVersion = op.expectedVersion;
        if (expectedVersion == null || !expectedVersion.matches(stored)) {
          _markRotationPending(state, PluginAccountFailure.stale);
          _completeRefresh(state, op);
          return;
        }
        final validation = validatePluginLoginCredential(
          state.site,
          credential,
          _nowMillis,
        );
        if (validation != null) {
          _markRotationPending(state, validation);
          _completeRefresh(state, op);
          return;
        }
        if (credential.patAuth != stored.patAuth) {
          _markRotationPending(state, PluginAccountFailure.invalidCredential);
          _completeRefresh(state, op);
          return;
        }
        if (credential.uid != stored.uid) {
          _markRotationPending(state, PluginAccountFailure.identityMismatch);
          _completeRefresh(state, op);
          return;
        }
        final record = _recordFromCredential(
          state.site,
          credential,
          stored.localId,
        );
        final encoded = _encodeRecord(record);
        if (encoded == null) {
          _markRotationPending(state, PluginAccountFailure.invalidCredential);
          _completeRefresh(state, op);
          return;
        }
        op.writeStarted = true;
        try {
          await _secretStore.write(state.site.wireName, encoded);
        } on Object {
          if (_isRefreshActive(state, op)) {
            _markRotationPending(state, PluginAccountFailure.writeFailed);
            _completeRefresh(state, op);
          }
          return;
        }
        if (!_isRefreshActive(state, op)) {
          return;
        }
        final cleared = _nextMetadata(
          session,
          meta,
          pendingRotation: false,
          disconnected: false,
        );
        try {
          await session.writeMetadata(cleared);
        } on PluginAccountCoordinationException {
          if (_isRefreshActive(state, op)) {
            _markRotationPending(
              state,
              PluginAccountFailure.coordinationFailed,
            );
            _completeRefresh(state, op);
          }
          return;
        }
        if (!_isRefreshActive(state, op)) {
          return;
        }
        _setHealthyRecord(state, record, revision: cleared.revision);
        _completeRefresh(state, op);
      });
    } on PluginAccountCoordinationException {
      coordinationFailed = true;
    }
    if (coordinationFailed && _isRefreshActive(state, op)) {
      _markRotationPending(state, PluginAccountFailure.coordinationFailed);
      _completeRefresh(state, op);
    }
  }

  Future<PluginAccountSnapshot> _reloadForRefreshLocked(
    _SiteState state,
    _CoordinationSession session,
    PluginAccountMetadata meta, {
    String? expectedLocalId,
    String? expectedUid,
  }) async {
    if (meta.disconnected) {
      await _clearDisconnectedLocked(state, session, meta);
      return _snapshot(state.site);
    }
    if (meta.pendingRotation) {
      _markRotationPending(state, PluginAccountFailure.pendingRotation);
      return _snapshot(state.site);
    }
    state.rotationPending = false;
    final read = await _readSecret(state.site);
    if (read.failed) {
      state.failure = PluginAccountFailure.readFailed;
      return _snapshot(state.site);
    }
    final raw = read.raw;
    if (raw == null) {
      _setStoredAbsent(state);
    } else {
      final record = _AccountRecord.decode(raw, state.site);
      if (record == null) {
        _setInvalidStoredRecord(state);
      } else {
        final guardLocalId = expectedLocalId ?? state.observed?.localId;
        final guardUid = expectedUid ?? state.observed?.uid;
        if (guardLocalId != null &&
            (record.localId != guardLocalId || record.uid != guardUid)) {
          state.failure = PluginAccountFailure.stale;
        } else {
          _setHealthyRecord(state, record, revision: meta.revision);
        }
      }
    }
    return _snapshot(state.site);
  }

  _RefreshOperation? _activeRefreshForRevision(
    _SiteState state,
    String revision,
  ) {
    final activeOp = _activeRefreshes[_refreshKey(state)];
    if (activeOp != null &&
        !activeOp.done.isCompleted &&
        activeOp.rotationRevision == revision) {
      return activeOp;
    }
    return null;
  }

  bool _isRefreshActive(_SiteState state, _RefreshOperation op) =>
      state.refresh == op && !op.done.isCompleted;

  String _refreshKey(_SiteState state) {
    final coordination = _coordination;
    if (coordination == null) {
      return 'local:${identityHashCode(state)}';
    }
    return coordination.lockKeyFor(state.site);
  }

  void _registerRefresh(_SiteState state, _RefreshOperation op) {
    _activeRefreshes[_refreshKey(state)] = op;
    op.registered = true;
  }

  void _unregisterRefresh(_SiteState state, _RefreshOperation op) {
    if (!op.registered) {
      return;
    }
    final key = _refreshKey(state);
    if (identical(_activeRefreshes[key], op)) {
      _activeRefreshes.remove(key);
    }
    op.registered = false;
  }

  PluginAccountSnapshot _completeRefresh(
    _SiteState state,
    _RefreshOperation op, {
    PluginAccountFailure? failureOverride,
    PluginAccountSnapshot? snapshot,
  }) {
    op.timer?.cancel();
    op.timer = null;
    _unregisterRefresh(state, op);
    if (state.refresh == op) {
      state.refresh = null;
    }
    final result =
        snapshot ?? _snapshot(state.site, failureOverride: failureOverride);
    if (!op.done.isCompleted) {
      op.done.complete(result);
    }
    return result;
  }

  void _abortRefresh(
    _SiteState state,
    _RefreshOperation refresh,
    PluginAccountFailure failure,
  ) {
    if (state.refresh != refresh) {
      return;
    }
    refresh.timer?.cancel();
    refresh.timer = null;
    _unregisterRefresh(state, refresh);
    state.refresh = null;
    if (refresh.rotationRevision != null) {
      state.record = null;
      state.storedInvalid = false;
      state.rotationPending = true;
    }
    if (!state.cleanupPending) {
      state.failure = failure;
    }
    if (!refresh.done.isCompleted) {
      refresh.done.complete(_snapshot(state.site, failureOverride: failure));
    }
  }

  PluginAccountSnapshot _snapshot(
    ModelPluginSite site, {
    PluginAccountFailure? failureOverride,
  }) {
    final state = _sites[site]!;
    final record = state.record;
    PluginAccountStatus status;
    PluginAccountFailure? failure = failureOverride ?? state.failure;
    if (state.disconnecting) {
      status = PluginAccountStatus.disconnecting;
      if (failureOverride == null) {
        failure = null;
      }
    } else if (state.cleanupPending) {
      status = PluginAccountStatus.cleanupFailed;
      if (failureOverride == null) {
        failure = PluginAccountFailure.deleteFailed;
      }
    } else if (state.attempt != null) {
      status = PluginAccountStatus.authorizing;
    } else if (state.rotationPending) {
      status = PluginAccountStatus.needsRelogin;
      if (failureOverride == null && failure == null) {
        failure = PluginAccountFailure.pendingRotation;
      }
    } else if (state.storedInvalid) {
      status = PluginAccountStatus.needsRelogin;
      if (failureOverride == null) {
        failure = PluginAccountFailure.invalidStoredRecord;
      }
    } else if (record != null) {
      if (record.expiresAtMillis <= _nowMillis) {
        status = PluginAccountStatus.needsRelogin;
        if (failureOverride == null) {
          failure = PluginAccountFailure.sessionExpired;
        }
      } else {
        status = PluginAccountStatus.connected;
      }
    } else {
      status = PluginAccountStatus.disconnected;
    }
    return PluginAccountSnapshot(
      site: site,
      status: status,
      modelsSynced: false,
      expiresAtMillis: record?.expiresAtMillis,
      failure: failure,
    );
  }

  String _newRevision() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  String _newLocalId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }
}

class _CoordinationSession {
  _CoordinationSession.file(PluginAccountCoordinationLock lock)
    : _lock = lock,
      _state = null,
      _revision = null;

  _CoordinationSession.memory(_SiteState state, String Function() newRevision)
    : _lock = null,
      _state = state,
      _revision = newRevision;

  final PluginAccountCoordinationLock? _lock;
  final _SiteState? _state;
  final String Function()? _revision;

  Future<PluginAccountMetadata?> readMetadata() {
    final lock = _lock;
    return lock != null
        ? lock.readMetadata()
        : Future<PluginAccountMetadata?>.value(_state!.memoryMetadata);
  }

  Future<void> writeMetadata(PluginAccountMetadata metadata) async {
    final lock = _lock;
    if (lock != null) {
      await lock.writeMetadata(metadata);
    } else {
      _state!.memoryMetadata = metadata;
    }
  }

  String newRevision() => _lock?.newRevision() ?? _revision!();
}

class _SiteState {
  _SiteState(this.site);

  final ModelPluginSite site;
  _AccountRecord? record;
  _ObservedAccount? observed;
  bool storedInvalid = false;
  bool cleanupPending = false;
  bool disconnecting = false;
  bool rotationPending = false;
  PluginAccountFailure? failure;
  _Attempt? attempt;
  _RefreshOperation? refresh;
  PluginAccountMetadata? memoryMetadata;
  Future<PluginAccountSnapshot>? disconnectFuture;
  Future<void> tail = Future<void>.value();
}

class _Attempt {
  final PluginLoginCancellation cancellation = PluginLoginCancellation._();
  final Completer<PluginAccountSnapshot> done =
      Completer<PluginAccountSnapshot>();
  Timer? timer;
  String? revision;
  bool writeStarted = false;
}

class _RefreshOperation {
  final Completer<PluginAccountSnapshot> done =
      Completer<PluginAccountSnapshot>();
  String? rotationRevision;
  String? expectedUid;
  String? expectedLocalId;
  _RecordVersion? expectedVersion;
  Timer? timer;
  bool writeStarted = false;
  bool registered = false;
}

class _ObservedAccount {
  _ObservedAccount(_AccountRecord record, this.revision)
    : localId = record.localId,
      uid = record.uid,
      version = _RecordVersion(record);

  final String localId;
  final String uid;
  final String? revision;
  final _RecordVersion version;

  bool matchesGeneration(String? currentRevision, _AccountRecord record) =>
      currentRevision == revision && version.matches(record);
}

class _RecordVersion {
  _RecordVersion(_AccountRecord record)
    : machineId = record.machineId,
      expiresAtMillis = record.expiresAtMillis,
      deviceToken = record.deviceToken,
      deviceRefresh = record.deviceRefresh,
      chatToken = record.chatToken,
      chatRefresh = record.chatRefresh,
      deviceChat = record.deviceChat,
      patAuth = record.patAuth;

  final String machineId;
  final int expiresAtMillis;
  final String deviceToken;
  final String? deviceRefresh;
  final String chatToken;
  final String? chatRefresh;
  final bool deviceChat;
  final bool patAuth;

  bool matches(_AccountRecord record) =>
      machineId == record.machineId &&
      expiresAtMillis == record.expiresAtMillis &&
      deviceToken == record.deviceToken &&
      deviceRefresh == record.deviceRefresh &&
      chatToken == record.chatToken &&
      chatRefresh == record.chatRefresh &&
      deviceChat == record.deviceChat &&
      patAuth == record.patAuth;
}

class _SecretRead {
  const _SecretRead(this.raw, this.failed);

  final String? raw;
  final bool failed;
}

class _AccountRecord {
  const _AccountRecord({
    required this.site,
    required this.localId,
    required this.uid,
    required this.machineId,
    required this.expiresAtMillis,
    required this.deviceToken,
    required this.deviceRefresh,
    required this.chatToken,
    required this.chatRefresh,
    required this.deviceChat,
    required this.patAuth,
  });

  final ModelPluginSite site;
  final String localId;
  final String uid;
  final String machineId;
  final int expiresAtMillis;
  final String deviceToken;
  final String? deviceRefresh;
  final String chatToken;
  final String? chatRefresh;
  final bool deviceChat;
  final bool patAuth;

  String encode() => jsonEncode(<String, Object?>{
    'version': patAuth
        ? pluginAccountPatRecordVersion
        : pluginAccountRecordVersion,
    'localId': localId,
    'uid': uid,
    'site': site.wireName,
    'machineId': machineId,
    'expiresAt': expiresAtMillis,
    'deviceToken': deviceToken,
    'deviceRefresh': deviceRefresh,
    'chatToken': chatToken,
    'chatRefresh': chatRefresh,
    'deviceChat': deviceChat,
    if (patAuth) 'patAuth': true,
  });

  static _AccountRecord? decode(String raw, ModelPluginSite expectedSite) {
    try {
      if (utf8.encode(raw).length > pluginAccountMaxRecordBytes) {
        return null;
      }
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      final version = decoded['version'];
      if (version is! int ||
          (version != pluginAccountRecordVersion &&
              version != pluginAccountPatRecordVersion)) {
        return null;
      }
      final patAuth = version == pluginAccountPatRecordVersion;
      final keys = patAuth ? _patRecordKeys : _recordKeys;
      if (decoded.length != keys.length || !keys.every(decoded.containsKey)) {
        return null;
      }
      if (patAuth && decoded['patAuth'] != true) {
        return null;
      }
      final localId = decoded['localId'];
      final uid = decoded['uid'];
      final site = decoded['site'];
      final machineId = decoded['machineId'];
      final expiresAt = decoded['expiresAt'];
      final deviceToken = decoded['deviceToken'];
      final rawDeviceRefresh = decoded['deviceRefresh'];
      final chatToken = decoded['chatToken'];
      final rawChatRefresh = decoded['chatRefresh'];
      final deviceChat = decoded['deviceChat'];
      if (site is! String || site != expectedSite.wireName) {
        return null;
      }
      if (localId is! String || !_validLocalId(localId)) {
        return null;
      }
      if (uid is! String || machineId is! String) {
        return null;
      }
      if (expiresAt is! int || expiresAt <= 0 || expiresAt > _maxEpochMillis) {
        return null;
      }
      if (deviceToken is! String) {
        return null;
      }
      if (rawDeviceRefresh != null && rawDeviceRefresh is! String) {
        return null;
      }
      final deviceRefresh = rawDeviceRefresh as String?;
      if (chatToken is! String) {
        return null;
      }
      if (rawChatRefresh != null && rawChatRefresh is! String) {
        return null;
      }
      final chatRefresh = rawChatRefresh as String?;
      if (deviceChat is! bool) {
        return null;
      }
      if (_validateCredentialFields(
            site: expectedSite,
            uid: uid,
            machineId: machineId,
            expiresAtMillis: expiresAt,
            deviceToken: deviceToken,
            deviceRefresh: deviceRefresh,
            chatToken: chatToken,
            chatRefresh: chatRefresh,
            deviceChat: deviceChat,
            patAuth: patAuth,
          ) !=
          null) {
        return null;
      }
      return _AccountRecord(
        site: expectedSite,
        localId: localId,
        uid: uid,
        machineId: machineId,
        expiresAtMillis: expiresAt,
        deviceToken: deviceToken,
        deviceRefresh: deviceRefresh,
        chatToken: chatToken,
        chatRefresh: chatRefresh,
        deviceChat: deviceChat,
        patAuth: patAuth,
      );
    } on Object {
      return null;
    }
  }
}

const _recordKeys = <String>{
  'version',
  'localId',
  'uid',
  'site',
  'machineId',
  'expiresAt',
  'deviceToken',
  'deviceRefresh',
  'chatToken',
  'chatRefresh',
  'deviceChat',
};

const _patRecordKeys = <String>{..._recordKeys, 'patAuth'};

/// Shared by desktop handoff, initial sign-in and refresh. Only the adapter
/// can additionally check which flow and transaction produced the credential.
PluginAccountFailure? validatePluginLoginCredential(
  ModelPluginSite site,
  PluginLoginCredential credential,
  int nowMillis,
) {
  if (credential.site != site) return PluginAccountFailure.siteMismatch;
  final failure = _validateCredentialFields(
    site: site,
    uid: credential.uid,
    machineId: credential.machineId,
    expiresAtMillis: credential.expiresAtMillis,
    deviceToken: credential.deviceToken,
    deviceRefresh: credential.deviceRefresh,
    chatToken: credential.chatToken,
    chatRefresh: credential.chatRefresh,
    deviceChat: credential.deviceChat,
    patAuth: credential.patAuth,
  );
  if (failure != null) return failure;
  return credential.expiresAtMillis <= nowMillis
      ? PluginAccountFailure.sessionExpired
      : null;
}

PluginAccountFailure? _validateCredentialFields({
  required ModelPluginSite site,
  required String uid,
  required String machineId,
  required int expiresAtMillis,
  required String deviceToken,
  required String? deviceRefresh,
  required String chatToken,
  required String? chatRefresh,
  required bool deviceChat,
  required bool patAuth,
}) {
  if (!_validIdentifier(uid) || !_validIdentifier(machineId)) {
    return PluginAccountFailure.invalidCredential;
  }
  if (!_validToken(chatToken)) {
    return PluginAccountFailure.invalidCredential;
  }
  if (chatRefresh != null && !_validToken(chatRefresh)) {
    return PluginAccountFailure.invalidCredential;
  }
  if (expiresAtMillis > _maxEpochMillis) {
    return PluginAccountFailure.invalidCredential;
  }
  if (patAuth) {
    if (deviceToken != '' || deviceRefresh != null || deviceChat) {
      return PluginAccountFailure.invalidCredential;
    }
    if (_isRawPatValue(chatToken) ||
        (chatRefresh != null && _isRawPatValue(chatRefresh))) {
      return PluginAccountFailure.invalidCredential;
    }
    return null;
  }
  if (!_validToken(deviceToken)) {
    return PluginAccountFailure.invalidCredential;
  }
  if (deviceRefresh != null && !_validToken(deviceRefresh)) {
    return PluginAccountFailure.invalidCredential;
  }
  if (deviceChat) {
    if (site != ModelPluginSite.qoderCn) {
      return PluginAccountFailure.invalidCredential;
    }
    if (chatToken != deviceToken || chatRefresh != deviceRefresh) {
      return PluginAccountFailure.invalidCredential;
    }
  }
  return null;
}

bool _isRawPatValue(String token) => token.trim().startsWith('pt-');

const _maxEpochMillis = 8640000000000000;

final RegExp _localIdPattern = RegExp(r'^[0-9a-f]{32}$');
final RegExp _controlChars = RegExp(r'[\x00-\x1f\x7f]');

bool _validLocalId(String value) => _localIdPattern.hasMatch(value);

bool _validIdentifier(String value) {
  if (value.trim().isEmpty || value.length > 1024) {
    return false;
  }
  if (_controlChars.hasMatch(value)) {
    return false;
  }
  try {
    return utf8.encode(value).length <= 4096;
  } on Object {
    return false;
  }
}

bool _validToken(String value) {
  if (value.trim().isEmpty || value.length > 32 * 1024) {
    return false;
  }
  if (_controlChars.hasMatch(value)) {
    return false;
  }
  try {
    return utf8.encode(value).length <= 32 * 1024;
  } on Object {
    return false;
  }
}
