import 'dart:async';
import 'dart:convert';

import '../model_provider.dart';
import '../model_providers.dart';
import '../secret_store.dart';
import 'model_plugin_transport.dart';
import 'plugin_accounts.dart';
import 'plugin_offline_channel.dart';
import 'plugin_preview.dart';

/// Single-use offline operation created by a [PluginPreviewChannelFactory].
abstract interface class PluginPreviewChannel {
  Future<PluginOfflineResult> run();
  void cancel();
}

/// Adapts the concrete v2 [PluginOfflineChannel] to [PluginPreviewChannel].
final class PluginPreviewOfflineChannel implements PluginPreviewChannel {
  PluginPreviewOfflineChannel(this.channel);

  final PluginOfflineChannel channel;

  @override
  Future<PluginOfflineResult> run() => channel.run();

  @override
  void cancel() => channel.cancel();
}

/// Creates one fresh v2 offline channel for [site] and [purpose]. Each
/// returned channel is used for exactly one operation.
typedef PluginPreviewChannelFactory = FutureOr<PluginPreviewChannel> Function(
  ModelPluginSite site,
  PluginOfflinePurpose purpose,
);

/// Synchronous message sink shaped like `AgentIsolate.write`.
typedef PluginPreviewAgentSend = void Function(Map<String, Object?> message);

/// Session-validated binding of one published preview model to an agent's
/// synchronous message sink.
///
/// Every forwarded message synchronously revalidates the exact published
/// provider object, model, catalog generation and account. When the binding's
/// publication, account or provider is invalidated, it becomes permanently
/// invalid and sends exactly one interrupt control request to withdraw pending
/// approvals. Messages offered after that are dropped.
final class PluginPreviewAgentBinding {
  PluginPreviewAgentBinding._(
    this._session,
    this._send, {
    required this.site,
    required this.provider,
    required this.model,
  });

  final ModelPluginSite site;
  final ModelProvider provider;
  final String model;
  PluginPreviewSession? _session;
  PluginPreviewAgentSend? _send;
  bool _active = true;

  bool get active => _active;

  /// Forwards [message] only while the captured publication remains valid.
  /// The first rejected message retires this binding; a rejected message is
  /// never forwarded.
  void write(Map<String, Object?> message) {
    if (!_active) return;
    final session = _session;
    if (session == null || !session._canForwardAgent(this)) {
      _invalidate();
      return;
    }
    final send = _send;
    if (send != null) send(message);
  }

  /// Unbinds this agent and releases its sink without sending anything.
  void dispose() {
    if (!_active && _session == null && _send == null) return;
    _active = false;
    final session = _session;
    _session = null;
    _send = null;
    session?._forgetAgent(this);
  }

  void _invalidate() {
    if (!_active) return;
    _active = false;
    final session = _session;
    _session = null;
    final send = _send;
    _send = null;
    session?._forgetAgent(this);
    if (send == null) return;
    try {
      send(<String, Object?>{
        'type': 'control_request',
        'request_id': 'interrupt',
        'request': <String, Object?>{'subtype': 'interrupt'},
      });
    } on Object {
      // A failing sink cannot revive the binding or leak past revocation.
    }
  }
}

/// Explicit simulated login mode for [PluginPreviewSession.login].
enum PluginPreviewLoginMethod {
  browser(PluginOfflinePurpose.simulatedAuth),
  pat(PluginOfflinePurpose.simulatedPat);

  const PluginPreviewLoginMethod(this.purpose);

  final PluginOfflinePurpose purpose;
}

/// Fixed, sanitized error raised by the preview session's gated responder.
class PluginPreviewSessionException implements Exception {
  const PluginPreviewSessionException(this.message);

  final String message;

  @override
  String toString() => message;
}

const _unavailableException = PluginPreviewSessionException(
  pluginPreviewUnavailableMessage,
);
const _failedException = PluginPreviewSessionException(
  pluginPreviewFailedMessage,
);

/// Offline, in-memory simulated preview session.
///
/// The session owns a private [MemorySecretStore] and an uncoordinated
/// [PluginAccountManager]; it never persists credentials, never accepts a real
/// secret store, and never hands tokens to callers or responders. It is for
/// explicit preview/test wiring only and has no production entry point.
///
/// Successful login only establishes a simulated account. Models become
/// selectable only after [syncCatalog] succeeds with a non-empty valid catalog
/// for the current account generation; account changes, failures, expiry,
/// cancellation, disconnect and close invalidate published catalogs, chat
/// bindings and active streams.
class PluginPreviewSession {
  PluginPreviewSession({
    required this._responder,
    required this._channelFactory,
    DateTime Function()? now,
    this._syncTimeout = const Duration(seconds: 30),
  }) : _now = now ?? DateTime.now {
    _registry = PluginPreviewRegistry(
      responder: _GatedPreviewResponder(this),
      retainHistoricalProviders: true,
    );
    _accounts = PluginAccountManager.uncoordinated(
      secretStore: _secretStore,
      loginAdapter: _SessionLoginAdapter(this),
      now: _now,
    );
  }

  final PluginPreviewResponder _responder;
  final PluginPreviewChannelFactory _channelFactory;
  final DateTime Function() _now;
  final Duration _syncTimeout;
  final MemorySecretStore _secretStore = MemorySecretStore();
  late final PluginPreviewRegistry _registry;
  late final PluginAccountManager _accounts;
  final Map<ModelPluginSite, _SiteState> _sites = {
    for (final site in ModelPluginSite.values) site: _SiteState(),
  };
  bool _closed = false;
  Future<void>? _closing;

  /// Registry to hand to [ModelProxy]. Its responder is the session gate, not
  /// the injected responder, so direct registry use cannot bypass session
  /// checks.
  PluginPreviewRegistry get registry => _registry;

  /// Sanitized account snapshot for [site]. Also drops an expired or invalid
  /// catalog before returning.
  PluginAccountSnapshot snapshot(ModelPluginSite site) {
    _recheckSite(site);
    if (_closed) return _failureSnapshot(site, PluginAccountFailure.closed);
    final account = _accounts.snapshot(site);
    return PluginAccountSnapshot(
      site: site,
      status: account.status,
      modelsSynced: _sites[site]!.published != null,
      expiresAtMillis: account.expiresAtMillis,
      failure: account.failure,
    );
  }

  /// Fresh read-only selection snapshot over currently published catalogs.
  /// Callers dispose the returned store after use.
  ModelProviders memorySelection() {
    _recheckAllSites();
    return _registry.memorySelection();
  }

  /// Current provider from the latest [memorySelection] snapshot, if any.
  ModelProvider? providerFor(ModelPluginSite site) {
    _recheckSite(site);
    return _registry.providerFor(site);
  }

  /// Binds the exact published [provider] object's [model] to a synchronous
  /// agent [send] callback. Returns null unless the current publication,
  /// account, provider identity and model are all valid. The returned binding
  /// is revoked with one interrupt as soon as its site's publication or
  /// account is invalidated.
  PluginPreviewAgentBinding? bindAgent({
    required ModelProvider provider,
    required String model,
    required PluginPreviewAgentSend send,
  }) {
    final registryBinding = _registry.bindingFor(provider);
    if (registryBinding == null) return null;
    final site = registryBinding.site;
    if (!_canServeAgentSite(site, provider, model)) return null;
    final binding = PluginPreviewAgentBinding._(
      this,
      send,
      site: site,
      provider: provider,
      model: model,
    );
    _sites[site]!.agents.add(binding);
    return binding;
  }

  /// Starts a simulated login using [method]. Concurrent calls with the same
  /// method join the in-flight attempt; a different method while any login is
  /// in flight returns `busy` without side effects. A successful login never
  /// publishes models.
  Future<PluginAccountSnapshot> login(
    ModelPluginSite site, {
    PluginPreviewLoginMethod method = PluginPreviewLoginMethod.browser,
  }) {
    if (_closed) {
      return Future.value(_failureSnapshot(site, PluginAccountFailure.closed));
    }
    final state = _sites[site]!;
    final existing = state.loginFuture;
    if (existing != null) {
      if (state.loginMethod == method) return existing;
      return Future.value(_failureSnapshot(site, PluginAccountFailure.busy));
    }
    _invalidateAccount(site, bumpGeneration: true);
    final generation = state.generation;
    final capture = _LoginCapture(generation, method);
    state.loginCapture = capture;
    state.loginMethod = method;
    final future = _runLogin(site, state, capture);
    state.loginFuture = future;
    return future;
  }

  Future<PluginAccountSnapshot> _runLogin(
    ModelPluginSite site,
    _SiteState state,
    _LoginCapture capture,
  ) async {
    try {
      final snapshot = await _accounts.login(site);
      if (_closed) return _failureSnapshot(site, PluginAccountFailure.closed);
      final identity = capture.identity;
      if (snapshot.status == PluginAccountStatus.connected &&
          snapshot.failure == null &&
          identity != null &&
          state.loginCapture == capture &&
          state.generation == capture.generation &&
          snapshot.expiresAtMillis == identity.expiresAtMillis) {
        state.identity = identity;
      }
      return snapshot;
    } on Object {
      if (_closed) return _failureSnapshot(site, PluginAccountFailure.closed);
      return _failureSnapshot(site, PluginAccountFailure.authFailed);
    } finally {
      if (state.loginCapture == capture) state.loginCapture = null;
      state.loginFuture = null;
      state.loginMethod = null;
    }
  }

  /// Explicitly synchronizes the current account's simulated catalog. Returns
  /// true only when a non-empty valid catalog is published for the current
  /// account generation. The old catalog is unpublished immediately when this
  /// call starts, so failures and late results cannot revive it.
  Future<bool> syncCatalog(ModelPluginSite site) async {
    if (_closed) return false;
    final state = _sites[site]!;
    if (state.loginFuture != null || state.sync != null) return false;
    _invalidateCatalog(site, bumpGeneration: true);
    final identity = state.identity;
    if (identity == null || !_accountValid(site)) {
      _invalidateAccount(site, bumpGeneration: true);
      return false;
    }
    final generation = state.generation;
    final op = _SyncOperation(generation: generation, identity: identity);
    state.sync = op;
    final timeout = Completer<void>();
    final timer = Timer(_syncTimeout, () {
      if (!timeout.isCompleted) timeout.complete();
    });
    bool operationCurrent() =>
        !_closed &&
        !op.cancelled &&
        identical(state.sync, op) &&
        state.generation == generation &&
        state.identity == identity;
    try {
      final factoryFuture = Future<PluginPreviewChannel>.sync(
        () => _channelFactory(site, PluginOfflinePurpose.simulatedCatalog),
      );
      final opened = await _raceOperation(factoryFuture, op, timeout.future);
      if (opened.stopped) {
        op.cancel();
        unawaited(
          factoryFuture.then<void>((late) {
            _cancelPreviewChannel(late);
          }, onError: (Object _) {}),
        );
        return false;
      }
      if (opened.failed) return false;
      final channel = opened.value!;
      op.attach(channel);
      if (!operationCurrent()) {
        op.cancel();
        return false;
      }
      if (!_accountValid(site)) {
        _invalidateAccount(site, bumpGeneration: true);
        return false;
      }
      final runFuture = Future<PluginOfflineResult>.sync(channel.run);
      final ran = await _raceOperation(runFuture, op, timeout.future);
      if (ran.stopped) {
        op.cancel();
        return false;
      }
      if (ran.failed || !operationCurrent()) {
        op.cancel();
        return false;
      }
      if (!_accountValid(site)) {
        _invalidateAccount(site, bumpGeneration: true);
        return false;
      }
      final result = ran.value!;
      if (result is! PluginOfflineCatalogResult || result.site != site) {
        return false;
      }
      final catalog = _catalogFrom(result);
      if (catalog == null) return false;
      final published = _PublishedCatalog(
        generation: generation,
        uid: identity.uid,
        expiresAtMillis: identity.expiresAtMillis,
        catalog: catalog,
      );
      state.published = published;
      _registry.bind(site, catalog);
      _scheduleExpiry(site, published);
      return true;
    } finally {
      timer.cancel();
      if (identical(state.sync, op)) state.sync = null;
    }
  }

  Future<_RaceResult<T>> _raceOperation<T>(
    Future<T> future,
    _SyncOperation op,
    Future<void> timeout,
  ) => Future.any<_RaceResult<T>>([
    future.then<_RaceResult<T>>(
      (value) => _RaceResult<T>.value(value),
      onError: (Object _) => _RaceResult<T>.failed(),
    ),
    op.whenCancelled.then<_RaceResult<T>>((_) => _RaceResult<T>.stopped()),
    timeout.then<_RaceResult<T>>((_) => _RaceResult<T>.stopped()),
  ]);

  /// Cancels the site's in-flight login and any catalog sync, and makes the
  /// published catalog and active chats immediately unavailable.
  Future<PluginAccountSnapshot> cancel(ModelPluginSite site) async {
    if (_closed) {
      return _failureSnapshot(site, PluginAccountFailure.closed);
    }
    final state = _sites[site]!;
    _invalidateCatalog(site, bumpGeneration: true);
    state.loginCapture = null;
    _cancelSync(state);
    try {
      return await _accounts.cancel(site);
    } on Object {
      return _failureSnapshot(site, PluginAccountFailure.cancelled);
    }
  }

  /// Disconnects the simulated account for [site] and clears all its preview
  /// bindings and active chats. The other site is unaffected.
  Future<PluginAccountSnapshot> disconnect(ModelPluginSite site) async {
    if (_closed) {
      return _failureSnapshot(site, PluginAccountFailure.closed);
    }
    _invalidateAccount(site, bumpGeneration: true);
    try {
      return await _accounts.disconnect(site);
    } on Object {
      return _failureSnapshot(site, PluginAccountFailure.deleteFailed);
    }
  }

  /// Closes the session, cancels every channel and active chat, unpublishes
  /// all catalogs and clears the in-memory account manager. Safe to call more
  /// than once.
  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    _closed = true;
    for (final site in ModelPluginSite.values) {
      _invalidateAccount(site, bumpGeneration: true);
    }
    final closing = _finishClose();
    _closing = closing;
    return closing;
  }

  Future<void> _finishClose() async {
    try {
      await Future.wait([
        for (final site in ModelPluginSite.values) _accounts.disconnect(site),
      ]);
    } on Object {
      // The private memory store never fails; closing stays sanitized.
    }
    try {
      await _accounts.close();
    } on Object {
      // The manager reports sanitized snapshots; closing never leaks errors.
    }
  }

  Future<PluginPreviewChannel?> _openChannel(
    ModelPluginSite site,
    PluginOfflinePurpose purpose,
  ) async {
    try {
      return await Future<PluginPreviewChannel>.sync(
        () => _channelFactory(site, purpose),
      );
    } on Object {
      return null;
    }
  }

  bool _accountValid(ModelPluginSite site) {
    final identity = _sites[site]!.identity;
    if (identity == null) return false;
    final snapshot = _accounts.snapshot(site);
    if (snapshot.status != PluginAccountStatus.connected ||
        snapshot.failure != null) {
      return false;
    }
    if (snapshot.expiresAtMillis != identity.expiresAtMillis) return false;
    return identity.expiresAtMillis > _nowMillis;
  }

  int get _nowMillis => _now().millisecondsSinceEpoch;

  void _recheckAllSites() {
    for (final site in ModelPluginSite.values) {
      _recheckSite(site);
    }
  }

  void _recheckSite(ModelPluginSite site) {
    final state = _sites[site]!;
    if (_closed || !_accountValid(site)) {
      if (state.identity != null ||
          state.published != null ||
          state.sync != null ||
          state.runs.isNotEmpty ||
          state.agents.isNotEmpty) {
        _invalidateAccount(site, bumpGeneration: true);
      }
      return;
    }
    final published = state.published;
    if (published == null) return;
    final identity = state.identity!;
    if (state.generation != published.generation ||
        identity.uid != published.uid ||
        identity.expiresAtMillis != published.expiresAtMillis) {
      _invalidateCatalog(site, bumpGeneration: true);
    }
  }

  void _invalidateCatalog(
    ModelPluginSite site, {
    required bool bumpGeneration,
  }) {
    final state = _sites[site]!;
    if (bumpGeneration) state.generation++;
    _clearPublished(site, state);
  }

  void _invalidateAccount(
    ModelPluginSite site, {
    required bool bumpGeneration,
  }) {
    final state = _sites[site]!;
    if (bumpGeneration) state.generation++;
    state.identity = null;
    state.loginCapture = null;
    _clearPublished(site, state);
    _cancelSync(state);
  }

  void _clearPublished(ModelPluginSite site, _SiteState state) {
    state.published = null;
    state.expiryTimer?.cancel();
    state.expiryTimer = null;
    _registry.unbind(site);
    _cancelRuns(state);
    _revokeAgents(state);
  }

  void _revokeAgents(_SiteState state) {
    if (state.agents.isEmpty) return;
    final agents = List<PluginPreviewAgentBinding>.of(state.agents);
    state.agents.clear();
    for (final agent in agents) {
      agent._invalidate();
    }
  }

  void _forgetAgent(PluginPreviewAgentBinding agent) {
    _sites[agent.site]?.agents.remove(agent);
  }

  void _cancelSync(_SiteState state) {
    final sync = state.sync;
    if (sync == null) return;
    state.sync = null;
    sync.cancel();
  }

  void _cancelRuns(_SiteState state) {
    if (state.runs.isEmpty) return;
    final runs = List<_GateRun>.of(state.runs);
    state.runs.clear();
    for (final run in runs) {
      run.cancelByInvalidation();
    }
  }

  void _scheduleExpiry(ModelPluginSite site, _PublishedCatalog published) {
    final state = _sites[site]!;
    state.expiryTimer?.cancel();
    state.expiryTimer = null;
    final remaining = published.expiresAtMillis - _nowMillis;
    if (remaining <= 0) return;
    state.expiryTimer = Timer(Duration(milliseconds: remaining), () {
      state.expiryTimer = null;
      if (_closed) return;
      final current = state.published;
      if (state.generation != published.generation ||
          current == null ||
          current.generation != published.generation) {
        return;
      }
      if (_nowMillis < published.expiresAtMillis) return;
      _invalidateAccount(site, bumpGeneration: true);
    });
  }

  PluginPreviewCatalog? _catalogFrom(PluginOfflineCatalogResult result) {
    final models = result.models;
    if (models.isEmpty || models.length > pluginPreviewMaxCatalogModels) {
      return null;
    }
    final seen = <String>{};
    final entries = <PluginPreviewModel>[];
    for (final model in models) {
      if (!_modelIdPattern.hasMatch(model.id)) return null;
      if (!seen.add(model.id)) return null;
      if (!_validPreviewLabel(model.name)) return null;
      entries.add(PluginPreviewModel(id: model.id, label: model.name));
    }
    return PluginPreviewCatalog(
      synced: true,
      models: List.unmodifiable(entries),
    );
  }

  PluginAccountSnapshot _failureSnapshot(
    ModelPluginSite site,
    PluginAccountFailure failure,
  ) => PluginAccountSnapshot(
    site: site,
    status: PluginAccountStatus.disconnected,
    modelsSynced: false,
    expiresAtMillis: null,
    failure: failure,
  );

  bool _publicationValid(
    ModelPluginSite site,
    int generation,
    _LoginIdentity identity,
  ) {
    if (_closed) return false;
    final state = _sites[site]!;
    final published = state.published;
    final current = state.identity;
    return published != null &&
        current != null &&
        state.generation == generation &&
        published.generation == generation &&
        published.uid == identity.uid &&
        published.expiresAtMillis == identity.expiresAtMillis &&
        current.uid == identity.uid &&
        current.expiresAtMillis == identity.expiresAtMillis &&
        identity.expiresAtMillis > _nowMillis &&
        _accountValid(site);
  }

  bool _canServeAgentSite(
    ModelPluginSite site,
    ModelProvider provider,
    String model,
  ) {
    if (_closed) return false;
    _recheckSite(site);
    if (_closed) return false;
    final state = _sites[site]!;
    final published = state.published;
    final identity = state.identity;
    if (published == null || identity == null) return false;
    if (!_publicationValid(site, published.generation, identity)) return false;
    final binding = _registry.bindingFor(provider);
    if (binding == null || binding.site != site) return false;
    if (!binding.allowsModel(model)) return false;
    return published.catalog.models.any(
      (entry) => entry.id == model && entry.available,
    );
  }

  bool _canForwardAgent(PluginPreviewAgentBinding agent) =>
      _canServeAgentSite(agent.site, agent.provider, agent.model);

  Stream<List<int>> _respond(PluginPreviewRequest request) {
    final site = request.site;
    _recheckSite(site);
    final state = _sites[site]!;
    final published = state.published;
    final identity = state.identity;
    if (published == null ||
        identity == null ||
        !_publicationValid(site, published.generation, identity) ||
        request.body['model'] != request.model ||
        request.body['stream'] != true ||
        !published.catalog.models.any(
          (model) => model.id == request.model && model.available,
        )) {
      throw _unavailableException;
    }
    return _gateStream(
      site: site,
      request: request,
      generation: published.generation,
      identity: identity,
    );
  }

  Stream<List<int>> _gateStream({
    required ModelPluginSite site,
    required PluginPreviewRequest request,
    required int generation,
    required _LoginIdentity identity,
  }) {
    late StreamController<List<int>> controller;
    StreamSubscription<List<int>>? subscription;
    _GateRun? run;
    var finished = false;

    void unregister() {
      final current = run;
      run = null;
      if (current != null) {
        current.done = true;
        _sites[site]!.runs.remove(current);
      }
    }

    void finishWithError(PluginPreviewSessionException error) {
      if (finished) return;
      finished = true;
      unregister();
      final sub = subscription;
      subscription = null;
      if (sub != null) {
        unawaited(sub.cancel().catchError((Object _) {}));
      }
      if (!controller.isClosed) {
        controller.addError(error);
        unawaited(controller.close());
      }
    }

    bool canServe() {
      _recheckSite(site);
      return _publicationValid(site, generation, identity);
    }

    controller = StreamController<List<int>>(
      onListen: () {
        if (finished) return;
        if (!canServe()) {
          finishWithError(_unavailableException);
          return;
        }
        final gateRun = _GateRun(() => finishWithError(_unavailableException));
        run = gateRun;
        _sites[site]!.runs.add(gateRun);
        final Stream<List<int>> source;
        try {
          source = _responder.respond(request);
        } on Object {
          finishWithError(_failedException);
          return;
        }
        if (finished) return;
        try {
          subscription = source.listen(
            (chunk) {
              if (finished) return;
              if (!canServe()) {
                finishWithError(_unavailableException);
                return;
              }
              controller.add(chunk);
            },
            onError: (Object _, StackTrace _) {
              if (finished) return;
              finishWithError(_failedException);
            },
            onDone: () {
              if (finished) return;
              finished = true;
              unregister();
              if (!controller.isClosed) unawaited(controller.close());
            },
          );
        } on Object {
          finishWithError(_failedException);
        }
      },
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () async {
        if (!finished) finished = true;
        unregister();
        final sub = subscription;
        subscription = null;
        if (sub != null) {
          try {
            await sub.cancel();
          } on Object {
            // Cancellation itself never leaks an error.
          }
        }
      },
    );
    return controller.stream;
  }
}

abstract final class _Patterns {
  static final RegExp syntheticToken = RegExp(
    r'^synthetic-[A-Za-z0-9][A-Za-z0-9._-]{0,199}$',
  );
}

void _cancelPreviewChannel(PluginPreviewChannel channel) {
  try {
    channel.cancel();
  } on Object {
    // Cancellation itself never leaks an error.
  }
}

class _RaceResult<T> {
  const _RaceResult.value(this.value) : failed = false, stopped = false;
  const _RaceResult.failed() : value = null, failed = true, stopped = false;
  const _RaceResult.stopped() : value = null, failed = false, stopped = true;

  final T? value;
  final bool failed;
  final bool stopped;
}

final RegExp _modelIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$');
final RegExp _controlChars = RegExp(r'[\x00-\x1f\x7f]');

bool _validPreviewLabel(String value) =>
    value.trim().isNotEmpty &&
    value.length <= 128 &&
    !_controlChars.hasMatch(value) &&
    utf8.encode(value).length <= 512;

class _LoginIdentity {
  const _LoginIdentity({required this.uid, required this.expiresAtMillis});

  final String uid;
  final int expiresAtMillis;
}

class _LoginCapture {
  _LoginCapture(this.generation, this.method);

  final int generation;
  final PluginPreviewLoginMethod method;
  _LoginIdentity? identity;
}

class _PublishedCatalog {
  const _PublishedCatalog({
    required this.generation,
    required this.uid,
    required this.expiresAtMillis,
    required this.catalog,
  });

  final int generation;
  final String uid;
  final int expiresAtMillis;
  final PluginPreviewCatalog catalog;
}

class _SyncOperation {
  _SyncOperation({required this.generation, required this.identity});

  final int generation;
  final _LoginIdentity identity;
  final Completer<void> _cancelled = Completer<void>();
  PluginPreviewChannel? channel;
  bool _channelCancelled = false;

  bool get cancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  void attach(PluginPreviewChannel value) {
    channel = value;
    if (cancelled) _cancelChannel();
  }

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
    _cancelChannel();
  }

  void _cancelChannel() {
    final current = channel;
    if (current == null || _channelCancelled) return;
    _channelCancelled = true;
    _cancelPreviewChannel(current);
  }
}

class _GateRun {
  _GateRun(this._cancel);

  final void Function() _cancel;
  bool done = false;

  void cancelByInvalidation() {
    if (done) return;
    done = true;
    _cancel();
  }
}

class _SiteState {
  int generation = 0;
  _LoginIdentity? identity;
  _PublishedCatalog? published;
  _LoginCapture? loginCapture;
  Future<PluginAccountSnapshot>? loginFuture;
  PluginPreviewLoginMethod? loginMethod;
  _SyncOperation? sync;
  Timer? expiryTimer;
  final Set<_GateRun> runs = {};
  final Set<PluginPreviewAgentBinding> agents = {};
}

class _GatedPreviewResponder implements PluginPreviewResponder {
  _GatedPreviewResponder(this._session);

  final PluginPreviewSession _session;

  @override
  Stream<List<int>> respond(PluginPreviewRequest request) =>
      _session._respond(request);
}

class _SessionLoginAdapter implements PluginAccountLoginAdapter {
  _SessionLoginAdapter(this._session);

  final PluginPreviewSession _session;

  @override
  Future<PluginLoginCredential> authorize({
    required ModelPluginSite site,
    required PluginLoginCancellation cancellation,
  }) async {
    final state = _session._sites[site]!;
    final capture = state.loginCapture;
    if (capture == null || _session._closed) {
      throw _failedException;
    }
    final cancelledOpen = Object();
    PluginPreviewChannel? channel;
    var cancelled = false;
    final cancelFuture = cancellation.whenCancelled.then((_) {
      cancelled = true;
      final current = channel;
      if (current != null) _cancelPreviewChannel(current);
      return cancelledOpen;
    });
    final openFuture = _session._openChannel(site, capture.method.purpose);
    final first = await Future.any<Object?>([openFuture, cancelFuture]);
    if (cancelled || identical(first, cancelledOpen)) {
      unawaited(
        openFuture.then<void>((late) {
          if (late != null) _cancelPreviewChannel(late);
        }, onError: (Object _) {}),
      );
      throw _failedException;
    }
    final openedChannel = first as PluginPreviewChannel?;
    channel = openedChannel;
    if (openedChannel == null || cancellation.isCancelled) {
      if (openedChannel != null) _cancelPreviewChannel(openedChannel);
      throw _failedException;
    }
    if (_session._closed ||
        state.loginCapture != capture ||
        state.generation != capture.generation) {
      _cancelPreviewChannel(openedChannel);
      throw _failedException;
    }
    final runFuture = Future<PluginOfflineResult>.sync(openedChannel.run);
    final Object? ran;
    try {
      ran = await Future.any<Object?>([runFuture, cancelFuture]);
    } on Object {
      throw _failedException;
    }
    if (cancelled ||
        identical(ran, cancelledOpen) ||
        cancellation.isCancelled ||
        _session._closed ||
        state.loginCapture != capture ||
        state.generation != capture.generation) {
      throw _failedException;
    }
    if (ran is! PluginOfflineResult) {
      throw _failedException;
    }
    final result = ran;
    if (result is! PluginOfflineAuthResult || result.site != site) {
      throw _failedException;
    }
    if (!_Patterns.syntheticToken.hasMatch(result.syntheticToken)) {
      throw _failedException;
    }
    final identity = result.identity;
    final isPat = capture.method == PluginPreviewLoginMethod.pat;
    if (isPat) {
      if (identity == null ||
          identity.uid != result.uid ||
          !_validPreviewLabel(identity.label)) {
        throw _failedException;
      }
    } else if (identity != null && identity.uid != result.uid) {
      throw _failedException;
    }
    capture.identity = _LoginIdentity(
      uid: result.uid,
      expiresAtMillis: result.expiresAtMillis,
    );
    return PluginLoginCredential(
      site: site,
      uid: result.uid,
      machineId: 'synthetic-machine-${site.wireName}',
      expiresAtMillis: result.expiresAtMillis,
      deviceToken: isPat ? '' : result.syntheticToken,
      deviceRefresh: null,
      chatToken: result.syntheticToken,
      chatRefresh: null,
      deviceChat: false,
      patAuth: isPat,
    );
  }
}
