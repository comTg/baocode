import 'dart:async';
import 'dart:convert';
import 'dart:math';

import '../secret_store.dart';
import 'model_plugin_transport.dart';

const pluginAccountRecordVersion = 1;
const pluginAccountMaxRecordBytes = 64 * 1024;
const pluginAccountDefaultLoginTimeout = Duration(minutes: 15);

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

/// In-process account state for both community plugin sites. A [SecretStore]
/// must be injected explicitly.
class PluginAccountManager {
  PluginAccountManager({
    required SecretStore secretStore,
    required PluginAccountLoginAdapter loginAdapter,
    DateTime Function()? now,
    Duration loginTimeout = pluginAccountDefaultLoginTimeout,
  }) : _now = now ?? DateTime.now,
       _loginTimeout = loginTimeout {
    _secretStore = secretStore;
    _loginAdapter = loginAdapter;
    if (loginTimeout <= Duration.zero) {
      throw ArgumentError.value(
        loginTimeout,
        'loginTimeout',
        'must be positive',
      );
    }
  }

  late final SecretStore _secretStore;
  late final PluginAccountLoginAdapter _loginAdapter;
  final DateTime Function() _now;
  final Duration _loginTimeout;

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
      String? raw;
      var readFailed = false;
      try {
        raw = await _secretStore.read(site.wireName);
      } on Object {
        readFailed = true;
      }
      if (_closed) {
        return _snapshot(site, failureOverride: PluginAccountFailure.closed);
      }
      if (readFailed) {
        state.failure = PluginAccountFailure.readFailed;
        return _snapshot(site);
      }
      if (raw == null) {
        state.record = null;
        state.storedInvalid = false;
        state.failure = null;
      } else {
        final record = _AccountRecord.decode(raw, site);
        if (record == null) {
          state.record = null;
          state.storedInvalid = true;
          state.failure = PluginAccountFailure.invalidStoredRecord;
        } else {
          state.record = record;
          state.storedInvalid = false;
          state.failure = record.expiresAtMillis <= _nowMillis
              ? PluginAccountFailure.sessionExpired
              : null;
        }
      }
      return _snapshot(site);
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
        _startAttempt(state, attempt);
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
    state.disconnecting = true;
    state.failure = null;
    final future = _serialize(
      state,
      () => _deleteAndReset(state, attempt, PluginAccountFailure.cancelled),
    );
    state.disconnectFuture = future;
    return future;
  }

  Future<void> close() async {
    if (!_closed) {
      _closed = true;
      for (final state in _sites.values) {
        final attempt = state.attempt;
        if (attempt == null || attempt.writeStarted) {
          continue;
        }
        _abortAttempt(state, attempt, PluginAccountFailure.closed);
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

  bool _isActive(_SiteState state, _Attempt attempt) =>
      state.attempt == attempt;

  void _startAttempt(_SiteState state, _Attempt attempt) {
    if (!_isActive(state, attempt)) {
      return;
    }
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
      onError: (Object _, StackTrace _) {
        if (!_isActive(state, attempt)) {
          return;
        }
        unawaited(
          _serialize<void>(state, () async {
            _failAttempt(state, attempt, PluginAccountFailure.authFailed);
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

  Future<PluginAccountSnapshot> _deleteAndReset(
    _SiteState state,
    _Attempt? attempt,
    PluginAccountFailure abortFailure,
  ) async {
    var deleted = false;
    try {
      await _secretStore.delete(state.site.wireName);
      deleted = true;
    } on Object {
      deleted = false;
    }
    state.disconnecting = false;
    state.disconnectFuture = null;
    if (deleted) {
      state.cleanupPending = false;
      state.record = null;
      state.storedInvalid = false;
      state.failure = null;
    } else {
      state.cleanupPending = true;
      state.record = null;
      state.storedInvalid = false;
      state.failure = PluginAccountFailure.deleteFailed;
    }
    if (attempt != null && !attempt.done.isCompleted) {
      attempt.done.complete(
        _snapshot(state.site, failureOverride: abortFailure),
      );
    }
    return _snapshot(state.site);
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
    final validation = _validateCredential(state.site, credential, _nowMillis);
    if (validation != null) {
      _failAttempt(state, attempt, validation);
      return;
    }
    String? raw;
    var readFailed = false;
    try {
      raw = await _secretStore.read(state.site.wireName);
    } on Object {
      readFailed = true;
    }
    if (!_isActive(state, attempt)) {
      return;
    }
    if (readFailed) {
      _failAttempt(state, attempt, PluginAccountFailure.readFailed);
      return;
    }
    _AccountRecord? stored;
    if (raw == null) {
      state.record = null;
      state.storedInvalid = false;
    } else {
      stored = _AccountRecord.decode(raw, state.site);
      if (stored == null) {
        state.record = null;
        state.storedInvalid = true;
        _failAttempt(state, attempt, PluginAccountFailure.invalidStoredRecord);
        return;
      }
      state.record = stored;
      state.storedInvalid = false;
      if (stored.uid != credential.uid) {
        _failAttempt(state, attempt, PluginAccountFailure.identityMismatch);
        return;
      }
    }
    final record = _AccountRecord(
      site: state.site,
      localId: stored?.localId ?? _newLocalId(),
      uid: credential.uid,
      machineId: credential.machineId,
      expiresAtMillis: credential.expiresAtMillis,
      deviceToken: credential.deviceToken,
      deviceRefresh: credential.deviceRefresh,
      chatToken: credential.chatToken,
      chatRefresh: credential.chatRefresh,
      deviceChat: credential.deviceChat,
    );
    final encoded = record.encode();
    if (utf8.encode(encoded).length > pluginAccountMaxRecordBytes) {
      _failAttempt(state, attempt, PluginAccountFailure.invalidCredential);
      return;
    }
    if (!_isActive(state, attempt)) {
      return;
    }
    attempt.writeStarted = true;
    attempt.timer?.cancel();
    attempt.timer = null;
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
    state.record = record;
    state.storedInvalid = false;
    state.cleanupPending = false;
    state.failure = null;
    state.attempt = null;
    if (!attempt.done.isCompleted) {
      attempt.done.complete(_snapshot(state.site));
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

  PluginAccountFailure? _validateCredential(
    ModelPluginSite site,
    PluginLoginCredential credential,
    int nowMillis,
  ) {
    if (credential.site != site) {
      return PluginAccountFailure.siteMismatch;
    }
    if (!_validIdentifier(credential.uid) ||
        !_validIdentifier(credential.machineId) ||
        !_validToken(credential.deviceToken) ||
        !_validToken(credential.chatToken)) {
      return PluginAccountFailure.invalidCredential;
    }
    final deviceRefresh = credential.deviceRefresh;
    final chatRefresh = credential.chatRefresh;
    if ((deviceRefresh != null && !_validToken(deviceRefresh)) ||
        (chatRefresh != null && !_validToken(chatRefresh))) {
      return PluginAccountFailure.invalidCredential;
    }
    if (credential.deviceChat) {
      if (site != ModelPluginSite.qoderCn) {
        return PluginAccountFailure.invalidCredential;
      }
      if (credential.chatToken != credential.deviceToken ||
          chatRefresh != deviceRefresh) {
        return PluginAccountFailure.invalidCredential;
      }
    }
    if (credential.expiresAtMillis > _maxEpochMillis) {
      return PluginAccountFailure.invalidCredential;
    }
    if (credential.expiresAtMillis <= nowMillis) {
      return PluginAccountFailure.sessionExpired;
    }
    return null;
  }

  String _newLocalId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }
}

class _SiteState {
  _SiteState(this.site);

  final ModelPluginSite site;
  _AccountRecord? record;
  bool storedInvalid = false;
  bool cleanupPending = false;
  bool disconnecting = false;
  PluginAccountFailure? failure;
  _Attempt? attempt;
  Future<PluginAccountSnapshot>? disconnectFuture;
  Future<void> tail = Future<void>.value();
}

class _Attempt {
  final PluginLoginCancellation cancellation = PluginLoginCancellation._();
  final Completer<PluginAccountSnapshot> done =
      Completer<PluginAccountSnapshot>();
  Timer? timer;
  bool writeStarted = false;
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

  String encode() => jsonEncode(<String, Object?>{
    'version': pluginAccountRecordVersion,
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
      if (decoded.length != _recordKeys.length ||
          !_recordKeys.every(decoded.containsKey)) {
        return null;
      }
      final version = decoded['version'];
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
      if (version is! int || version != pluginAccountRecordVersion) {
        return null;
      }
      if (site is! String || site != expectedSite.wireName) {
        return null;
      }
      if (localId is! String || !_validLocalId(localId)) {
        return null;
      }
      if (uid is! String || !_validIdentifier(uid)) {
        return null;
      }
      if (machineId is! String || !_validIdentifier(machineId)) {
        return null;
      }
      if (expiresAt is! int || expiresAt <= 0 || expiresAt > _maxEpochMillis) {
        return null;
      }
      if (deviceToken is! String || !_validToken(deviceToken)) {
        return null;
      }
      String? deviceRefresh;
      if (rawDeviceRefresh != null) {
        if (rawDeviceRefresh is! String || !_validToken(rawDeviceRefresh)) {
          return null;
        }
        deviceRefresh = rawDeviceRefresh;
      }
      if (chatToken is! String || !_validToken(chatToken)) {
        return null;
      }
      String? chatRefresh;
      if (rawChatRefresh != null) {
        if (rawChatRefresh is! String || !_validToken(rawChatRefresh)) {
          return null;
        }
        chatRefresh = rawChatRefresh;
      }
      if (deviceChat is! bool) {
        return null;
      }
      if (deviceChat) {
        if (expectedSite != ModelPluginSite.qoderCn) {
          return null;
        }
        if (chatToken != deviceToken || chatRefresh != deviceRefresh) {
          return null;
        }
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
