import 'dart:async';
import 'dart:convert';

import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/plugins/plugin_desktop_login.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:flutter_test/flutter_test.dart';

const _qoder = ModelPluginSite.qoder;
const _cn = ModelPluginSite.qoderCn;
const String _pat = 'pt-synthetic-pat-123';
const String _machine = 'machine-synthetic-1';
const Duration _limit = Duration(seconds: 2);
const Duration _shortTimeout = Duration(milliseconds: 60);
final DateTime _now = DateTime.utc(2026, 12, 20, 12);
const _accCancel = PluginAccountFailure.cancelled;
const _accAuth = PluginAccountFailure.authFailed;
const _accBusy = PluginAccountFailure.alreadyAuthorizing;
const _fCancel = PluginDesktopLoginFailure.cancelled;
const _fInvalid = PluginDesktopLoginFailure.invalidCredential;
const _fMismatch = PluginDesktopLoginFailure.mismatch;
const _fTimeout = PluginDesktopLoginFailure.timeout;
const _fOperation = PluginDesktopLoginFailure.operationFailed;
const _fConfirm = PluginDesktopLoginFailure.confirmationFailed;
const _fNotApproved = PluginDesktopLoginFailure.notApproved;
typedef _PromptHandler = Future<String?> Function(Future<void> cancelled);
typedef _ExchangeHandler = Future<PluginDesktopLoginResult> Function(
  String pat,
  String transactionId,
  Future<void> cancelled,
);
Future<T> _mark<T>(List<String> events, String name, T value) async {
  events.add(name);
  return value;
}

class _Harness implements PluginAccountLoginAdapter {
  _Harness({
    bool production = false,
    QoderPatConfirmUser? confirm,
    Future<bool> Function()? storage,
    _PromptHandler? prompt,
    _ExchangeHandler? exchange,
    Duration timeout = const Duration(seconds: 5),
  }) : _confirm = confirm ?? ((_, _) async => true),
       _storage = storage ?? (() async => true),
       _prompt = prompt ?? ((_) async => _pat),
       _exchange = exchange ?? ((_, t, _) async => _result(t)) {
    adapter =
        (production
        ? PluginDesktopLoginAdapter.qoderPat
        : PluginDesktopLoginAdapter.qoderPatForTesting)(
          confirmPatUser: _confirmHook,
          isSecureStorageAvailable: _storageHook,
          prompt: _promptHook,
          exchange: _exchangeHook,
          now: () => _now,
          timeout: timeout,
        );
    manager = PluginAccountManager.uncoordinated(
      secretStore: store,
      loginAdapter: this,
      now: () => _now,
    );
    addTearDown(manager.close);
  }
  final MemorySecretStore store = MemorySecretStore();
  final List<Object> errors = <Object>[];
  final List<String> exchangePats = <String>[];
  final List<String> exchangeTransactions = <String>[];
  final QoderPatConfirmUser _confirm;
  final Future<bool> Function() _storage;
  final _PromptHandler _prompt;
  final _ExchangeHandler _exchange;
  late final PluginDesktopLoginAdapter adapter;
  late final PluginAccountManager manager;
  final List<int> counts = [0, 0, 0, 0];
  Future<bool> _confirmHook(ModelPluginSite site, Future<void> cancelled) {
    counts[0]++;
    return _confirm(site, cancelled);
  }

  Future<bool> _storageHook() {
    counts[1]++;
    return _storage();
  }

  Future<String?> _promptHook(Future<void> cancelled) {
    counts[2]++;
    return _prompt(cancelled);
  }

  Future<PluginDesktopLoginResult> _exchangeHook({
    required String pat,
    required String transactionId,
    required Future<void> cancelled,
  }) {
    counts[3]++;
    exchangePats.add(pat);
    exchangeTransactions.add(transactionId);
    return _exchange(pat, transactionId, cancelled);
  }

  @override
  Future<PluginLoginCredential> authorize({
    required ModelPluginSite site,
    required PluginLoginCancellation cancellation,
  }) async {
    try {
      return await adapter.authorize(site: site, cancellation: cancellation);
    } on Object catch (error) {
      errors.add(error);
      rethrow;
    }
  }

  PluginDesktopLoginException? get error {
    final last = errors.isEmpty ? null : errors.last;
    return last is PluginDesktopLoginException ? last : null;
  }

  Future<PluginDesktopLoginFailure?> failure() async {
    await _flush();
    return error?.failure;
  }

  Future<PluginAccountSnapshot> login([ModelPluginSite site = _qoder]) =>
      manager.login(site).timeout(_limit);
}

PluginLoginCredential _cred({
  ModelPluginSite site = _qoder,
  Duration validFor = const Duration(hours: 1),
  String uid = 'uid-pat-1',
  String machineId = _machine,
  String deviceToken = '',
  String? deviceRefresh,
  String chatToken = 'synthetic-chat-token-1',
  String? chatRefresh,
  bool deviceChat = false,
  bool patAuth = true,
}) => PluginLoginCredential(
  site: site,
  uid: uid,
  machineId: machineId,
  expiresAtMillis: _now.add(validFor).millisecondsSinceEpoch,
  deviceToken: deviceToken,
  deviceRefresh: deviceRefresh,
  chatToken: chatToken,
  chatRefresh: chatRefresh,
  deviceChat: deviceChat,
  patAuth: patAuth,
);
PluginDesktopLoginResult _result(
  String transactionId, {
  ModelPluginSite site = _qoder,
  String machineId = _machine,
  PluginLoginCredential? credential,
}) => PluginDesktopLoginResult(
  site: site,
  transactionId: transactionId,
  machineId: machineId,
  credential: credential ?? _cred(site: site, machineId: machineId),
);
Future<void> _flush() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Future<PluginAccountSnapshot> _loginFail(
  _Harness h,
  PluginDesktopLoginFailure expected, {
  ModelPluginSite site = _qoder,
}) async {
  final snapshot = await h.login(site);
  expect(snapshot.status, PluginAccountStatus.disconnected);
  expect(snapshot.failure, _accAuth);
  expect(await h.failure(), expected);
  return snapshot;
}

Future<void> _expectBad(
  String reason,
  PluginDesktopLoginResult Function(String) build,
  PluginDesktopLoginFailure expected,
) async {
  final h = _Harness(exchange: (_, t, _) async => build(t));
  final snapshot = await _loginFail(h, expected);
  expect(h.exchangeTransactions, hasLength(1), reason: reason);
  expect(await h.store.read('qoder'), isNull, reason: reason);
  final text = '$snapshot ${h.error}';
  expect(text, isNot(contains('synthetic')), reason: reason);
  expect(text, isNot(contains('secret')), reason: reason);
}

void main() {
  test('closed, domestic and gated flows stop before prompt', () async {
    expect(pluginPatLoginApprovedSites, isEmpty);
    final prod = _Harness(production: true);
    expect(prod.adapter.method, PluginDesktopLoginMethod.pat);
    for (final site in ModelPluginSite.values) {
      await _loginFail(prod, _fNotApproved, site: site);
    }
    final cn = _Harness();
    await _loginFail(cn, _fNotApproved, site: _cn);
    for (final h in [prod, cn]) {
      expect(h.counts, [0, 0, 0, 0]);
      expect(await h.store.read('qoder'), isNull);
    }
    final gates = <String, PluginDesktopLoginFailure>{
      'confirm-false': PluginDesktopLoginFailure.confirmationDeclined,
      'confirm-throw': _fConfirm,
      'storage-false': PluginDesktopLoginFailure.storageUnavailable,
      'storage-throw': PluginDesktopLoginFailure.storageUnavailable,
    };
    for (final entry in gates.entries) {
      final mode = entry.key;
      final h = _Harness(
        confirm: (site, cancelled) async {
          expect(site, _qoder);
          if (mode == 'confirm-throw') throw StateError('secret-confirm');
          return mode != 'confirm-false';
        },
        storage: () async {
          if (mode == 'storage-throw') throw StateError('secret-storage');
          return mode != 'storage-false';
        },
      );
      final snapshot = await _loginFail(h, entry.value);
      expect(h.counts, [1, mode.startsWith('confirm-') ? 0 : 1, 0, 0]);
      expect(await h.store.read('qoder'), isNull);
      expect('$snapshot ${h.error}', isNot(contains('secret-')));
    }
  });
  test('malformed PAT is rejected and prompt null cancels', () async {
    final invalid = <String>[
      '',
      'pt-',
      'PT-valid-suffix',
      ' pt-valid-suffix',
      'pt-valid-suffix ',
      'pt-valid suffix',
      'pt-valid\tsuffix',
      'pt-valid\u4e2d',
      'pt-${'a' * 4094}',
    ];
    for (final rawPat in invalid) {
      final h = _Harness(prompt: (_) async => rawPat);
      final snapshot = await _loginFail(h, _fInvalid);
      expect(h.counts, [1, 1, 1, 0]);
      expect(await h.store.read('qoder'), isNull);
      if (rawPat.length > 10) {
        expect('$snapshot ${h.error}', isNot(contains(rawPat)));
      }
    }
    final snapshot = await _Harness(prompt: (_) async => null).login();
    expect(snapshot.status, PluginAccountStatus.disconnected);
    expect(snapshot.failure, _accCancel);
  });
  test('confirmation, prompt and exchange errors stay sanitized', () async {
    for (final stage in ['confirm', 'prompt', 'exchange']) {
      for (final sync in [true, false]) {
        const raw = 'pt-secret-raw-value-123';
        Future<T> failOr<T>(String at, T value) {
          if (at != stage) return Future<T>.value(value);
          final error = StateError('$stage-secret $raw');
          if (sync) throw error;
          return Future<T>.error(error);
        }

        final input = stage == 'exchange' ? raw : _pat;
        final h = _Harness(
          confirm: (_, _) => failOr<bool>('confirm', true),
          prompt: (_) => failOr<String?>('prompt', input),
          exchange: (_, t, _) => failOr('exchange', _result(t)),
        );
        final snapshot = await h.login();
        final c = stage == 'confirm';
        final x = stage == 'exchange';
        expect(snapshot.failure, _accAuth, reason: '$stage-$sync');
        expect(await h.failure(), c ? _fConfirm : _fOperation);
        expect(h.counts, [1, c ? 0 : 1, c ? 0 : 1, x ? 1 : 0]);
        expect(await h.store.read('qoder'), isNull);
        expect('$snapshot ${h.error}', isNot(contains('secret')));
      }
    }
  });
  test('rejects result binding, mode, device, expiry and PAT leaks', () async {
    Future<void> badCred(String n, PluginLoginCredential c) =>
        _expectBad(n, (t) => _result(t, credential: c), _fInvalid);
    final cnCred = _cred(site: _cn);
    PluginDesktopLoginResult bs(String t) =>
        _result(t, site: _cn, credential: cnCred);
    await _expectBad('site', bs, _fMismatch);
    PluginDesktopLoginResult bt(String t) =>
        _result('txn-other', credential: _cred());
    await _expectBad('txn', bt, _fMismatch);
    PluginDesktopLoginResult bm(String t) =>
        _result(t, machineId: 'machine-other-1', credential: _cred());
    await _expectBad('machine', bm, _fMismatch);
    PluginDesktopLoginResult bp(String t) =>
        _result(t, machineId: 'machine-$_pat-x');
    await _expectBad('machine PAT', bp, _fInvalid);
    final ex = _cred(validFor: Duration.zero);
    PluginDesktopLoginResult be(String t) => _result(t, credential: ex);
    await _expectBad('expired', be, PluginDesktopLoginFailure.expired);
    final leaks = <String, PluginLoginCredential>{
      'browser': _cred(patAuth: false),
      'device token': _cred(deviceToken: 'device-secret-token-1'),
      'device refresh': _cred(deviceRefresh: 'device-secret-refresh-1'),
      'device chat': _cred(deviceChat: true),
      'uid equals PAT': _cred(uid: _pat),
      'uid contains PAT': _cred(uid: 'id-$_pat-x'),
      'machineId contains PAT': _cred(machineId: 'machine-1-$_pat-x'),
      'chat token contains PAT': _cred(chatToken: 'token-$_pat-x'),
      'chat refresh contains PAT': _cred(chatRefresh: 'refresh-$_pat-x'),
    };
    for (final entry in leaks.entries) {
      await badCred(entry.key, entry.value);
    }
  });
  test('cancel, timeout and same-tick races close pending stages', () async {
    for (final stage in ['confirm', 'prompt', 'exchange']) {
      for (final mode in [
        'cancel',
        'timeout',
        'cancelFirst',
        'completeFirst',
      ]) {
        final immediate = mode == 'cancelFirst' || mode == 'completeFirst';
        if (stage == 'exchange' && immediate) continue;
        final notified = Completer<void>();
        final cGate = Completer<bool>();
        final pGate = Completer<String?>();
        final eGate = Completer<PluginDesktopLoginResult>();
        late String txn;
        Future<T> arm<T>(Completer<T> gate, Future<void> cancelled) {
          cancelled.then((_) => notified.complete());
          return gate.future;
        }

        void complete() {
          if (stage == 'confirm') cGate.complete(true);
          if (stage == 'prompt') pGate.complete(_pat);
          if (stage == 'exchange') eGate.complete(_result(txn));
        }

        final h = _Harness(
          confirm: stage == 'confirm' ? (_, c) => arm(cGate, c) : null,
          prompt: stage == 'prompt' ? (c) => arm(pGate, c) : null,
          exchange: stage == 'exchange'
              ? (_, t, c) {
                  txn = t;
                  return arm(eGate, c);
                }
              : null,
          timeout: mode == 'timeout' ? _shortTimeout : Duration(seconds: 5),
        );
        final login = h.manager.login(_qoder);
        await _flush();
        if (mode == 'timeout') {
          final failed = await login.timeout(_limit);
          expect(failed.failure, _accAuth);
        } else if (mode == 'cancel') {
          final stopped = await h.manager.cancel(_qoder).timeout(_limit);
          final finished = await login.timeout(_limit);
          expect(stopped.failure, _accCancel);
          expect(finished.failure, _accCancel);
        } else {
          final Future<PluginAccountSnapshot> cancelled;
          if (mode == 'cancelFirst') {
            cancelled = h.manager.cancel(_qoder);
            complete();
          } else {
            complete();
            cancelled = h.manager.cancel(_qoder);
          }
          final stopped = await cancelled.timeout(_limit);
          final finished = await login.timeout(_limit);
          expect(stopped.failure, _accCancel);
          expect(finished.failure, _accCancel);
        }
        await notified.future.timeout(_limit);
        if (!immediate) complete();
        await _flush();
        expect(await h.failure(), mode == 'timeout' ? _fTimeout : _fCancel);
        final a = stage == 'confirm' ? 0 : 1;
        expect(h.counts, [1, a, a, stage == 'exchange' ? 1 : 0]);
        expect(await h.store.read('qoder'), isNull);
        expect('${h.error}', isNot(contains(_pat)));
      }
    }
  });
  test('success order, v2 record and concurrent single flight', () async {
    final events = <String>[];
    final maxPat = 'pt-${'a' * 4093}';
    var issued = 0;
    String nextPat() => ++issued == 1 ? maxPat : 'pt-synthetic-pat-2';
    final h = _Harness(
      confirm: (_, _) => _mark(events, 'confirm', true),
      storage: () => _mark(events, 'storage', true),
      prompt: (_) => _mark(events, 'prompt', nextPat()),
      exchange: (_, t, _) => _mark(events, 'exchange', _result(t)),
    );
    final snapshot = await h.login();
    expect(snapshot.status, PluginAccountStatus.connected);
    expect(events, ['confirm', 'storage', 'prompt', 'exchange']);
    expect(h.exchangePats, [maxPat]);
    expect(h.exchangeTransactions.single, matches(RegExp(r'^[0-9a-f]{32}$')));
    final raw = (await h.store.read('qoder'))!;
    expect(raw, isNot(contains(maxPat)));
    final record = jsonDecode(raw) as Map<String, dynamic>;
    expect(record['version'], pluginAccountPatRecordVersion);
    expect(record['patAuth'], isTrue);
    expect(record['site'], 'qoder');
    expect(record['uid'], 'uid-pat-1');
    expect(record['machineId'], _machine);
    expect([record['deviceToken'], record['deviceRefresh']], ['', null]);
    expect(record['deviceChat'], isFalse);
    expect(record['chatToken'], 'synthetic-chat-token-1');
    expect('$snapshot ${h.errors} $record', isNot(contains(maxPat)));
    expect('$snapshot ${h.errors}', isNot(contains('synthetic-chat-token-1')));
    expect((await h.login()).status, PluginAccountStatus.connected);
    expect(h.exchangeTransactions.toSet(), hasLength(2));
    expect((await h.store.read('qoder'))!, isNot(contains('synthetic-pat-2')));
    final promptGate = Completer<String?>();
    final exchangeGate = Completer<PluginDesktopLoginResult>();
    late String txn;
    final single = _Harness(
      prompt: (_) => promptGate.future,
      exchange: (_, t, _) {
        txn = t;
        return exchangeGate.future;
      },
    );
    final first = single.manager.login(_qoder);
    await _flush();
    expect((await single.login()).failure, _accBusy);
    expect(single.counts, [1, 1, 1, 0]);
    promptGate.complete(_pat);
    await _flush();
    expect((await single.login()).failure, _accBusy);
    expect(single.exchangeTransactions, hasLength(1));
    exchangeGate.complete(_result(txn));
    expect((await first.timeout(_limit)).status, PluginAccountStatus.connected);
    expect(await single.store.read('qoder'), isNot(contains(_pat)));
  });
}
