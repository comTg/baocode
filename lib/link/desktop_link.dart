import 'dart:async';
import 'dart:convert';

import 'package:bao_link/bao_link.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show TextSelection;

import '../chat/chat_feed.dart';
import '../chat/chat_models.dart';
import '../chat/chat_session.dart';
import '../chat/composer/composer_draft.dart';
import '../chat/review/change_review.dart' show RewindFile, RewindOutcome;
import '../kernel/kernel_types.dart';
import 'chat_codec.dart';
import 'interaction_codec.dart';
import 'linked_project_files.dart';
import 'linked_session_tools.dart';

/// A host authorized to be opened from this device.
class LinkedDesktop {
  const LinkedDesktop(this.id, this.device);

  final String id;
  final DeviceInfo device;

  String get name => device.name.isEmpty ? id.substring(0, 8) : device.name;

  Map<String, Object?> toJson() => {'id': id, 'device': device.toJson()};
}

/// The draft belongs to the host conversation, not the view that happens
/// to be open when a send is acknowledged. Never written to disk.
class LinkedDraft extends ChangeNotifier {
  String text = '';
  TextSelection selection = const TextSelection.collapsed(offset: 0);
  List<ImageAttachment> images = const [];
  int lastImageNumber = 0;
  final mentions = <String>{};
  bool sending = false;
  String? _sendId;

  int get _bytes =>
      text.length * 2 +
      images.fold<int>(0, (sum, image) => sum + image.bytes.length);

  void edit(String content, List<ImageAttachment> attachments) {
    if (text == content && listEquals(images, attachments)) return;
    text = content;
    images = attachments;
    _sendId = null;
    if (text.isEmpty) mentions.clear();
  }

  /// Keep the id on failure for a retry, including after switching away.
  /// Edits during the send invalidate the id, leaving the new draft alone.
  Future<void> send(Future<void> Function(String id) submit) async {
    if (sending) return;
    final id = _sendId ??= encodeKey(randomBytes(16));
    sending = true;
    try {
      await submit(id);
      if (_sendId == id) {
        edit('', const []);
        selection = const TextSelection.collapsed(offset: 0);
      }
    } finally {
      sending = false;
      notifyListeners();
    }
  }
}

class DesktopPairing {
  DesktopPairing._(this.host, this.code, this._peer, this.expires);

  final LinkedDesktop host;
  final List<String> code;
  final LinkPeer _peer;
  final DateTime expires;
}

/// Outgoing links to paired desktops. Several hosts can supply summaries, but
/// only the active host supplies the selected conversation.
class DesktopLink extends ChangeNotifier {
  DesktopLink({
    required this._connect,
    required this._identity,
    required this._device,
    required this._save,
    this._onRemoved,
  });

  final Future<LinkConnection> Function(LinkAddress) _connect;
  final LinkIdentity Function() _identity;
  final DeviceInfo Function() _device;
  final Future<void> Function() _save;
  final void Function(String id)? _onRemoved;
  final Map<String, LinkedDesktop> _hosts = {};
  final Map<String, _DesktopConnection> _connections = {};
  final Set<String> _dials = {};
  final Set<LinkPeer> _pairingPeers = {};
  final Map<String, LinkPeer> _confirming = {};
  final Map<(String, String), LinkedDraft> _drafts = {};
  // Only the identity, never a live subscription to a background conversation.
  final _lastSessions = <String, ({String id, String? draftProject})>{};
  static const _maxDrafts = 50;
  static const _maxDraftBytes = 32 * 1024 * 1024;

  List<LinkedDesktop> get hosts => List.unmodifiable(_hosts.values);
  LinkedDesktop? get host => _hosts[_activeId];
  LinkedDesktop? get filteredHost => _hosts[_filteredId];

  String? _activeId;
  String? _filteredId;
  bool _watchAll = false;
  bool _disposed = false;

  _DesktopConnection? get _active => _connections[_activeId];
  LinkPeer? get _peer => _active?.peer;
  LinkState? get state => _active?.state;
  LinkPathKind get path => _active?.path ?? LinkPathKind.none;
  Object? get connectionError => _active?.error;
  bool get connecting => _peer == null && _dials.contains(_activeId);
  bool get connected => _active?.connected ?? false;
  bool isConnected(String id) => _connections[id]?.connected ?? false;

  DesktopSession? session;
  Object? sessionError;
  bool readingEarlier = false;
  int _selection = 0;

  /// A snapshot from this host's current, authenticated connection only.
  LinkState? stateOf(String id) => _connections[id]?.liveState;

  /// Keep recent inactive drafts within an attachment budget. The open
  /// draft is always kept, even when its content alone exceeds the budget.
  LinkedDraft draftFor(String hostId, String sessionId) {
    final key = (hostId, sessionId);
    final current = _drafts.remove(key) ?? LinkedDraft();
    _drafts.removeWhere((_, draft) => draft.text.isEmpty && !draft.sending);
    var bytes = _drafts.values.fold<int>(0, (sum, draft) => sum + draft._bytes);
    while (_drafts.length >= _maxDrafts || bytes > _maxDraftBytes) {
      bytes -= _drafts.remove(_drafts.keys.first)!._bytes;
    }
    return _drafts[key] = current;
  }

  bool get canCreateSession => switch (_activeId) {
    final id? => canCreateSessionOn(id),
    null => false,
  };

  bool canCreateSessionOn(String id) {
    final link = _connections[id];
    return link != null &&
        !link.creating &&
        !link.forgetting &&
        link.liveState?.projects.isNotEmpty == true;
  }

  bool get supportsFilePreview => connected && _active!.filePreview;

  /// Whether the host lets this desktop browse its projects' files, as the
  /// phone does ([projectFilesOf]).
  bool get supportsProjectFiles => connected && _active!.projectFiles;

  /// The project [current] (a conversation of the host, or one being
  /// started) is in, as the host lists it; null while it is not known.
  ProjectInfo? projectOf(DesktopSession current) {
    final state = this.state;
    final id =
        current.draftProject ??
        state?.sessions
            .where((session) => session.id == current.id)
            .firstOrNull
            ?.project;
    return state?.projects.where((project) => project.id == id).firstOrNull;
  }

  /// [project]'s files on the host connected now, read through it: the
  /// same for as long as the connection is; null where it lets none.
  LinkedProjectFiles? projectFilesOf(ProjectInfo project) {
    final link = _active;
    final peer = link?.peer;
    if (link == null || peer == null || !supportsProjectFiles) return null;
    final kept = link.projectFileServices[project.id];
    if (kept != null &&
        identical(kept.peer, peer) &&
        kept.root == project.path) {
      return kept;
    }
    return link.projectFileServices[project.id] = LinkedProjectFiles(
      peer,
      project: project.id,
      root: project.path,
    );
  }

  LinkedSessionTools? toolsOf(DesktopSession current) {
    final link = _active;
    final peer = link?.peer;
    if (link == null ||
        peer == null ||
        !connected ||
        session != current ||
        (!link.gitChanges && !link.taskOutput && !link.sessionUsage)) {
      return null;
    }
    final kept = link.sessionTools;
    if (kept != null &&
        identical(kept.peer, peer) &&
        kept.session == current.id) {
      return kept;
    }
    return link.sessionTools = LinkedSessionTools(
      peer,
      current.id,
      gitChanges: link.gitChanges,
      taskOutput: link.taskOutput,
      sessionUsage: link.sessionUsage,
    );
  }

  bool get supportsQueueHold => supportsQueueActions && _active!.queueHold;
  bool get supportsQueueActions => connected && _active!.queueActions;
  bool get supportsChatActions => connected && _active!.chatActions;

  /// Kept while reconnecting so an open question can keep its draft answers.
  bool get supportsQuestionAnswers => _active?.questionAnswers == true;

  bool supportsChoice(String kind) =>
      connected &&
      switch (kind) {
        'model' || 'effort' => _active!.modelChoices,
        'mode' || 'permission' => _active!.sessionChoices,
        'context' => _active!.sessionControls,
        _ => false,
      };

  /// Whether the host takes the open conversation's own controls, as its
  /// card has them there: its turn and tasks stopped, its plan started, a
  /// message edited, its changes kept or undone, files sent and named.
  bool get supportsControls => connected && _active!.sessionControls;

  /// Whether the host [id] lets its conversations be renamed, pinned,
  /// archived or deleted from here.
  bool supportsSessionActionsOn(String id) => switch (_connections[id]) {
    final link? => link.connected && link.sessionControls,
    null => false,
  };

  void restore(Object? json) {
    if (_disposed) return;
    for (final entry in json is List ? json : const []) {
      if (entry
          case {
            'id': final String id,
            'device': final Map<String, Object?> device,
          }
          when keyOfDeviceId(id) != null) {
        _hosts[id] = LinkedDesktop(id, DeviceInfo.fromJson(device));
      }
    }
    _syncConnections();
    notifyListeners();
  }

  List<Map<String, Object?>> toJson() => [
    for (final host in _hosts.values) host.toJson(),
  ];

  Map<String, Object?> _hello() => {
    'name': _device().name,
    'system': _device().system,
    'client': desktopLinkClient,
    'ack': true,
  };

  LinkAddress _address(LinkedDesktop host) => LinkAddress(
    host.id,
    relays: host.device.direct
        ? const []
        : filterActiveRelays([...host.device.relays, ...defaultLinkRelays]),
    addrs: host.device.addrs,
  );

  Future<LinkPeer> _dial(
    LinkedDesktop host, {
    void Function(LinkConnection)? onConnection,
  }) async {
    final connection = await _connect(_address(host));
    try {
      if (_disposed) throw const LinkClosedException('Link unavailable');
      onConnection?.call(connection);
      if (connection.remote != host.id) {
        throw const LinkClosedException('Unexpected device');
      }
      return await LinkPeer.connect(connection, mirror: LinkSessionMirror());
    } on Object {
      connection.close();
      rethrow;
    }
  }

  Future<DesktopPairing> beginPairing(String link) async {
    if (_disposed) throw const LinkClosedException('Link unavailable');
    final PairingOffer offer;
    try {
      offer = PairingOffer.parse(link);
    } on Object {
      // A parsing exception can contain the entire secret invitation.
      throw const LinkRemoteException('invalidLink', 'Invalid invitation');
    }
    if (offer.expiredAt(DateTime.now())) {
      throw const LinkRemoteException('expiredLink', 'Invitation expired');
    }
    final identity = _identity();
    if (offer.id == identity.id) {
      throw const LinkRemoteException('sameDevice', 'This computer');
    }
    final host = LinkedDesktop(
      offer.id,
      DeviceInfo(
        name: offer.name,
        kind: '',
        system: '',
        direct: offer.direct,
        relays: offer.relays,
        addrs: offer.addrs,
      ),
    );
    final peer = await _dial(host);
    try {
      if (_disposed) throw const LinkClosedException('Link unavailable');
      _pairingPeers.add(peer);
      unawaited(peer.done.then((_) => _pairingPeers.remove(peer)));
      final response = await peer.call(LinkMethods.hello, {
        ..._hello(),
        'token': encodeKey(offer.token),
      });
      if (_disposed) throw const LinkClosedException('Link unavailable');
      if (response case {
        'desktop': true,
        'pairing': true,
        'approval': true,
        'device': final Map<String, Object?> device,
      }) {
        return DesktopPairing._(
          LinkedDesktop(offer.id, DeviceInfo.fromJson(device)),
          safetyCode(offer.key, identity.publicKey),
          peer,
          offer.expires,
        );
      }
      throw const LinkRemoteException(
        'desktopInvite',
        'Use a desktop invitation',
      );
    } on Object {
      unawaited(peer.close());
      rethrow;
    }
  }

  void cancelPairing(DesktopPairing pairing) {
    if (_pairingPeers.remove(pairing._peer)) unawaited(pairing._peer.close());
  }

  Future<void> confirmPairing(DesktopPairing pairing) async {
    final remaining = pairing.expires.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      throw const LinkRemoteException('expiredLink', 'Invitation expired');
    }
    final id = pairing.host.id;
    final peer = pairing._peer;
    if (_disposed ||
        !_pairingPeers.contains(peer) ||
        _confirming.containsKey(id) ||
        _connections[id]?.forgetting == true) {
      throw const LinkClosedException('Link unavailable');
    }
    _confirming[id] = peer;
    // An old dial must not authenticate after the pairing, since the host
    // keeps only the last authenticated connection for this client.
    _connections[id]?.pending?.close();
    try {
      final result = await peer.call(LinkMethods.confirm, const {}, remaining);
      if (!_pairingPeers.contains(peer) || peer.isClosed) {
        throw const LinkClosedException('Link unavailable');
      }
      if (result case {
        'desktop': true,
        'device': final Map<String, Object?> device,
      }) {
        _hosts[id] = LinkedDesktop(id, DeviceInfo.fromJson(device));
        _activate(id, reset: true);
        _connections.remove(id)?.detach();
        _filteredId = id;
        final link = _connections[id] = _DesktopConnection(id);
        _pairingPeers.remove(peer);
        _attach(link, peer, result);
        unawaited(_save());
      } else {
        throw const LinkRemoteException(
          'desktopInvite',
          'Use a desktop invitation',
        );
      }
    } finally {
      _confirming.remove(id);
      if (!_disposed) {
        _syncConnections();
        notifyListeners();
      }
    }
  }

  void _activate(String? id, {bool reset = false}) {
    if (_activeId == id && !reset) return;
    if (session case final previous?) {
      if (_activeId case final old? when _hosts.containsKey(old)) {
        _lastSessions[old] = (
          id: previous.id,
          draftProject: previous.draftProject,
        );
      }
      _unfollow(previous);
    }
    _lastSessions.remove(id);
    if (_active case final previous? when previous.liveState == null) {
      previous.state = null;
    }
    _activeId = id;
    _clearSession();
  }

  /// Chooses a sidebar filter and the corresponding conversation host.
  /// Null clears both, without dropping the live summaries in All mode.
  void selectHost(String? id) {
    if (_disposed || (id != null && !_hosts.containsKey(id))) return;
    if (_activeId == id && _filteredId == id) {
      if (id != null) reconnect();
      return;
    }
    final resume = _lastSessions[id];
    _filteredId = id;
    _activate(id);
    _syncConnections();
    final live = _active?.liveState;
    if (resume != null &&
        (live == null ||
            live.sessions.any((s) => s.id == resume.id) ||
            live.projects.any((p) => p.id == resume.draftProject))) {
      _selectSession(resume.id, draftProject: resume.draftProject);
    } else {
      notifyListeners();
    }
  }

  /// Remove the sidebar filter without leaving the conversation in view.
  void showAllHosts() {
    if (_disposed || _filteredId == null) return;
    _filteredId = null;
    _syncConnections();
    notifyListeners();
  }

  /// Changes the conversation host without changing the sidebar filter.
  void focusHost(String id) {
    if (_disposed || !_hosts.containsKey(id) || _activeId == id) return;
    _activate(id);
    _syncConnections();
    notifyListeners();
  }

  /// Opens a conversation without changing the sidebar filter.
  void openSessionOn(String hostId, String sessionId) {
    if (_disposed || !_hosts.containsKey(hostId)) return;
    _activate(hostId);
    _syncConnections();
    _selectSession(sessionId);
  }

  /// Keeps every paired host's summaries live when no desktop is filtered.
  /// Can be set before [restore]; no host is dialed until it is known.
  set watchAll(bool value) {
    if (_disposed || _watchAll == value) return;
    _watchAll = value;
    _syncConnections();
    notifyListeners();
  }

  bool get _watchingAll => _watchAll && _filteredId == null;

  void _syncConnections() {
    final wanted = {?_activeId, ?_filteredId, if (_watchingAll) ..._hosts.keys};
    for (final link in _connections.values.toList()) {
      // Let an in-flight unpair finish even if focus or the filter changes.
      if (!wanted.contains(link.id) && !link.forgetting) {
        _connections.remove(link.id);
        link.detach();
      }
    }
    for (final id in wanted) {
      final link = _connections.putIfAbsent(id, () => _DesktopConnection(id));
      if (link.unpaired && !_watchingAll) link.cancelRetry();
      if (link.retry != null) continue;
      if (link.unpaired) {
        // The same response also means the remote link is temporarily off.
        _retryLater(link);
      } else {
        _startDial(link);
      }
    }
  }

  Future<void> forget(String id) async {
    if (_disposed || !_hosts.containsKey(id)) return;
    if (_confirming[id] case final peer?) {
      _pairingPeers.remove(peer);
      unawaited(peer.close());
    }
    final link = _connections[id];
    if (link != null && link.forgetting) return;
    final peer = link?.peer;
    if (link != null && peer != null && !peer.isClosed) {
      link.forgetting = true;
      link.cancelRetry();
      try {
        await peer.call(
          LinkMethods.unpair,
          const {},
          const Duration(seconds: 3),
        );
      } on Object {
        // Forget locally even if the host went away.
      }
      if (_disposed || _connections[id] != link) return;
    }
    _removeHost(id);
  }

  void _removeHost(String id) {
    if (_hosts.remove(id) == null) return;
    _drafts.removeWhere((key, _) => key.$1 == id);
    _lastSessions.remove(id);
    if (_activeId == id) _activate(null);
    if (_filteredId == id) _filteredId = null;
    _connections.remove(id)?.detach();
    _syncConnections();
    _onRemoved?.call(id);
    unawaited(_save());
    notifyListeners();
  }

  void reconnect() {
    final link = _active;
    if (link == null || connecting || connected) return;
    link.cancelRetry();
    if (_startDial(link)) notifyListeners();
  }

  bool _startDial(_DesktopConnection link) {
    if (link.peer != null ||
        link.forgetting ||
        _confirming.containsKey(link.id)) {
      return false;
    }
    // An uncancelable dial may still be unwinding after this host left and
    // reentered the watched set. Never authenticate a second dial alongside it.
    if (!_dials.add(link.id)) return false;
    link.error = null;
    unawaited(_reconnect(link, _hosts[link.id]!));
    return true;
  }

  Future<void> _reconnect(_DesktopConnection link, LinkedDesktop host) async {
    bool current() =>
        _connections[link.id] == link && !_confirming.containsKey(link.id);
    LinkPeer? peer;
    try {
      peer = await _dial(
        host,
        onConnection: (connection) {
          if (!current()) throw const LinkClosedException('Link unavailable');
          link.pending = connection;
        },
      );
      if (!current()) return;
      final reply = await peer.call(LinkMethods.hello, _hello());
      if (!current()) return;
      if (reply case {
        'desktop': true,
        'device': final Map<String, Object?> device,
      }) {
        _hosts[link.id] = LinkedDesktop(link.id, DeviceInfo.fromJson(device));
        _attach(link, peer, reply);
        unawaited(_save());
        peer = null;
      } else {
        throw const LinkRemoteException(
          'desktopInvite',
          'Use a desktop invitation',
        );
      }
    } on Object catch (error) {
      if (current()) {
        link.error = error;
        _retryLater(link);
      }
    } finally {
      _dials.remove(link.id);
      link.pending = null;
      if (peer != null) unawaited(peer.close());
      if (!_disposed) {
        // If the dial was superseded, start any replacement that waited for it.
        if (_connections[link.id] != link) _syncConnections();
        notifyListeners();
      }
    }
  }

  void _retryLater(_DesktopConnection link) {
    if (link.forgetting || (link.unpaired && !_watchingAll)) return;
    final delay = 2 << link.attempt.clamp(0, 4);
    link.attempt++;
    link.retry = Timer(Duration(seconds: delay), () {
      link.retry = null;
      if (_startDial(link)) notifyListeners();
    });
  }

  void _attach(
    _DesktopConnection link,
    LinkPeer peer,
    Map<Object?, Object?> hello,
  ) {
    link
      ..peer = peer
      ..modelChoices = hello['modelChoices'] == true
      ..sessionChoices = hello['sessionChoices'] == true
      ..queueHold = hello['queueHold'] == true
      ..queueActions = hello['queueActions'] == true
      ..chatActions = hello['chatActions'] == true
      ..questionAnswers = hello['questionAnswers'] == true
      ..filePreview = hello['filePreview'] == true
      ..projectFiles = hello['projectFiles'] == true
      ..gitChanges = hello['gitChanges'] == true
      ..taskOutput = hello['taskOutput'] == true
      ..sessionUsage = hello['sessionUsage'] == true
      ..sessionControls = hello['sessionControls'] == true
      ..attempt = 0
      ..error = null
      ..events = peer.events.listen((event) => _event(link, peer, event));
    void updatePath(LinkPath point) {
      if (link.peer != peer || link.path == point.kind) return;
      link.path = point.kind;
      if (_active == link) notifyListeners();
    }

    var receivedPath = false;
    link.paths = peer.connection.paths.listen((point) {
      receivedPath = true;
      updatePath(point);
    }, onError: (Object _) {});
    // The native watcher first emits on a change or its next polling tick.
    unawaited(
      peer.connection.path().then<void>((point) {
        if (!receivedPath) updatePath(point);
      }, onError: (Object _) {}),
    );
    unawaited(
      peer.done.then((_) {
        if (link.peer != peer) return;
        link.detach();
        if (_active == link) {
          if (session case final current?) {
            current.ready = false;
            current.opening = false;
            current.resyncing = false;
          }
          readingEarlier = false;
        } else {
          link.state = null;
        }
        _retryLater(link);
        notifyListeners();
      }),
    );
    unawaited(_refresh(link, peer));
  }

  Future<void> _refresh(_DesktopConnection link, LinkPeer peer) async {
    final revision = link.stateRevision;
    try {
      final json = await peer.call(LinkMethods.state);
      if (link.peer != peer || peer.isClosed) return;
      if (revision == link.stateRevision && json is Map<String, Object?>) {
        _applyState(link, json);
      }
      if ((_peer, session) case (final active?, final current?)
          when active == peer && !current.ready && !current.opening) {
        unawaited(_open(peer, current));
      }
    } on Object catch (error) {
      if (link.peer != peer) return;
      link.error = error;
      unawaited(peer.close());
    }
  }

  void _applyState(_DesktopConnection link, Map<String, Object?> data) {
    final snapshot = link.state = LinkState.fromJson(data);
    link.hasLiveState = true;
    link.stateRevision++;
    if (_active == link && session != null) {
      final current = session!;
      if (snapshot.sessions.any((summary) => summary.id == current.id)) {
        current.draftProject = null;
      } else if (current.draftProject == null ||
          !snapshot.projects.any((p) => p.id == current.draftProject)) {
        _drafts.remove((link.id, current.id));
        _unfollow(current);
        _clearSession();
      }
    }
    notifyListeners();
  }

  void _event(_DesktopConnection link, LinkPeer peer, LinkEvent event) {
    if (link.peer != peer) return;
    if (event.name == LinkEvents.unpaired) {
      _removeHost(link.id);
      return;
    }
    final data = event.data;
    if (peer.isClosed || data is! Map<String, Object?>) return;
    if (event.name == LinkEvents.state) {
      _applyState(link, data);
      return;
    }
    if (_active != link) return;
    final current = session;
    if (current == null || data['session'] != current.id) return;
    switch (event.name) {
      case LinkEvents.session:
        current.apply(LinkSessionUpdate.fromJson(data));
        notifyListeners();
      case LinkEvents.earlier:
        current.prepend(
          (data['items'] as List?) ?? const [],
          data['earlier'] == true,
        );
        notifyListeners();
      case LinkEvents.resync:
        current.ready = false;
        if (!current.opening) unawaited(_open(peer, current));
    }
  }

  /// Opens a draft in [project] if the host and selection are still active.
  Future<bool> createSession(ProjectInfo project) async {
    final link = _active;
    final peer = link?.peer;
    if (link == null || peer == null || !canCreateSessionOn(link.id)) {
      return false;
    }
    final selection = _selection;
    link.creating = true;
    notifyListeners();
    bool selected() =>
        _peer == peer &&
        !peer.isClosed &&
        _selection == selection &&
        !link.forgetting;
    try {
      if (!selected()) return false;
      final reply = await peer.call(LinkMethods.draft, {'project': project.id});
      if (!selected()) {
        return false;
      }
      if (reply case {'session': final String id} when id.isNotEmpty) {
        _selectSession(id, draftProject: project.id);
        return true;
      }
      throw const LinkClosedException('No conversation returned');
    } finally {
      if (link.peer == peer) {
        link.creating = false;
        notifyListeners();
      }
    }
  }

  void openSession(String id) {
    if (!_disposed) _selectSession(id);
  }

  void _selectSession(String id, {String? draftProject}) {
    if (session?.id == id) return;
    if (session case final old?) _unfollow(old);
    _clearSession();
    final current = session = DesktopSession(
      id,
      draftProject: draftProject,
      link: this,
    );
    if (_peer case final peer? when !peer.isClosed) {
      unawaited(_open(peer, current));
    } else {
      notifyListeners();
    }
  }

  void _unfollow(DesktopSession current) {
    final peer = _peer;
    if (peer == null) return;
    unawaited(
      peer
          .call(LinkMethods.close, {'session': current.id})
          .then<void>((_) {}, onError: (Object _) {}),
    );
  }

  void _clearSession() {
    _selection++;
    session?.dispose();
    session = null;
    sessionError = null;
    readingEarlier = false;
  }

  void retrySession() {
    if ((_peer, session) case (final peer?, final current?)) {
      if (!current.opening) unawaited(_open(peer, current));
    }
  }

  Future<void> _open(LinkPeer peer, DesktopSession current) async {
    current.opening = true;
    sessionError = null;
    try {
      final opening = peer.call(LinkMethods.open, {
        'session': current.id,
        'window': current.wireCount < 100 ? 100 : current.wireCount,
      });
      notifyListeners();
      await opening;
    } on Object catch (error) {
      if (_peer == peer && session == current) sessionError = error;
    } finally {
      if (_peer == peer && session == current) {
        current.opening = false;
        notifyListeners();
        // The mirror delivers the open response before this continuation.
        // If it asked for a resync, retry once with its cleared baseline.
        if (_peer == peer &&
            session == current &&
            !current.ready &&
            sessionError == null) {
          if (current.resyncing) {
            sessionError = const LinkClosedException(
              'Conversation could not be synchronized',
            );
            notifyListeners();
          } else {
            current.resyncing = true;
            await _open(peer, current);
            current.resyncing = false;
          }
        }
      }
    }
  }

  /// Acknowledges the last turn actually displayed by the foreground view.
  void markSeen(DesktopSession current, String token) {
    final peer = _peer;
    if (peer == null ||
        peer.isClosed ||
        session != current ||
        current.pendingReadToken != token) {
      return;
    }
    current._lastReadToken = token;
    unawaited(
      peer
          .call(LinkMethods.markSeen, {
            'session': current.id,
            'readToken': token,
          })
          .then<void>(
            (_) {},
            onError: (Object _) {
              if (_peer == peer &&
                  session == current &&
                  current._lastReadToken == token) {
                current._lastReadToken = null;
              }
            },
          ),
    );
  }

  Future<void> earlier() async {
    if (readingEarlier) return;
    final current = session;
    if (current == null) return;
    final peer = _sessionPeer(current);
    readingEarlier = true;
    notifyListeners();
    try {
      await peer.call(LinkMethods.earlier, {
        'session': current.id,
        'count': 50,
      });
    } finally {
      if (_peer == peer && session == current) {
        readingEarlier = false;
        notifyListeners();
      }
    }
  }

  LinkPeer _sessionPeer(DesktopSession current) {
    final peer = _peer;
    if (peer == null || !connected || session != current || !current.ready) {
      throw const LinkClosedException('Session is disconnected');
    }
    return peer;
  }

  Future<void> send(
    DesktopSession current,
    String message,
    String id, {
    required bool suggestReplies,
    List<ImageAttachment> images = const [],
    List<String> mentions = const [],
    List<int> stashes = const [],
  }) async {
    final peer = _sessionPeer(current);
    if (stashes.isNotEmpty && !supportsChatActions) {
      throw const LinkRemoteException(
        LinkErrors.unsupported,
        'Stash references',
      );
    }
    if (images.isNotEmpty && !current.acceptsImages) {
      throw const LinkRemoteException(
        LinkErrors.unsupported,
        'The linked session does not accept images',
      );
    }
    if (images.fold(0, (sum, image) => sum + image.bytes.length) >
        LinkLimits.sendImages) {
      throw const LinkRemoteException('bad', 'The images are too large');
    }
    await peer.call(LinkMethods.send, {
      'session': current.id,
      ..._messageContent(message, images),
      'id': id,
      'suggest': suggestReplies,
      if (mentions.isNotEmpty && _active!.sessionControls) 'mentions': mentions,
      if (stashes.isNotEmpty) 'stashes': stashes,
    });
  }

  Future<Map<String, Object?>> chatMentions(DesktopSession current) async {
    if (!supportsChatActions) return const {};
    final reply = await _control(current, LinkMethods.chatMentions);
    return reply as Map<String, Object?>;
  }

  Future<void> editQueued(DesktopSession current, String id, String text) =>
      _control(current, LinkMethods.editQueued, {'id': id, 'text': text});

  Future<void> setQueuedHeld(
    DesktopSession current,
    String id,
    bool held,
  ) async {
    if (!supportsQueueHold) {
      throw const LinkRemoteException(LinkErrors.unsupported, 'Queue hold');
    }
    final reply = await _queueAction(
      current,
      LinkMethods.setQueuedHeld,
      id,
      held: held,
    );
    if (reply case {'changed': true}) return;
    throw const LinkRemoteException('gone', 'No longer queued');
  }

  Future<bool> cancelQueued(DesktopSession current, String id) async {
    final reply = await _queueAction(current, LinkMethods.cancelQueued, id);
    return switch (reply) {
      {'cancelled': true} => true,
      _ => false,
    };
  }

  Future<void> sendQueuedNow(DesktopSession current, String id) async {
    await _queueAction(current, LinkMethods.sendQueuedNow, id);
  }

  Future<void> moveQueued(DesktopSession current, String id, int index) async {
    await _queueAction(current, LinkMethods.moveQueued, id, index: index);
  }

  Future<Object?> _queueAction(
    DesktopSession current,
    String method,
    String id, {
    int? index,
    bool? held,
  }) {
    final peer = _sessionPeer(current);
    if (!supportsQueueActions) {
      throw const LinkRemoteException(LinkErrors.unsupported, 'Queue actions');
    }
    return peer.call(method, {
      'session': current.id,
      'id': id,
      'index': ?index,
      'held': ?held,
    });
  }

  /// A preview (or existence check) from the host currently following [current].
  /// Null if the host or conversation switched while the request was in flight.
  Future<Map<String, Object?>?> filePreview(
    DesktopSession current,
    String path, {
    bool stat = false,
  }) async {
    if (!supportsFilePreview) return null;
    final peer = _sessionPeer(current);
    bool stillCurrent() => _peer == peer && session == current && current.ready;
    try {
      final reply = await peer.call(LinkMethods.filePreview, {
        'session': current.id,
        'path': path,
        if (stat) 'stat': true,
      });
      if (!stillCurrent()) return null;
      if (reply is Map<String, Object?>) return reply;
      throw const FormatException('Invalid file preview');
    } on Object {
      if (stillCurrent()) rethrow;
      return null;
    }
  }

  Future<void> refreshQuota(DesktopSession current) async {
    await _sessionPeer(current)
        .call(LinkMethods.quota, {'session': current.id});
  }

  Future<void> choose(
    DesktopSession current,
    String kind,
    String option, {
    String? model,
  }) async {
    await _sessionPeer(current).call(LinkMethods.choose, {
      'session': current.id,
      'kind': kind,
      'option': option,
      'model': ?model,
    });
  }

  Future<void> answer(
    DesktopSession current,
    String request,
    InteractionAnswer answer,
  ) async {
    final peer = _sessionPeer(current);
    if (answer is QuestionAnswer && !supportsQuestionAnswers) {
      throw const LinkRemoteException(
        LinkErrors.unsupported,
        'Question answers',
      );
    }
    await peer.call(LinkMethods.answer, {
      'session': current.id,
      'request': request,
      'answer': InteractionCodec.encodeAnswer(answer),
    });
  }

  /// One of [current]'s own controls ([supportsControls]), asked of its
  /// host with [params].
  Future<Object?> _control(
    DesktopSession current,
    String method, [
    Map<String, Object?> params = const {},
  ]) {
    final peer = _sessionPeer(current);
    if (!_active!.sessionControls) {
      throw const LinkRemoteException(LinkErrors.unsupported, 'Controls');
    }
    return peer.call(method, {...params, 'session': current.id});
  }

  /// Stops [current]'s turn under way, its background tasks with it.
  Future<void> stop(DesktopSession current) =>
      _control(current, LinkMethods.stop);

  /// Stops [current]'s background task [task] (a command, a subagent).
  Future<void> stopTask(DesktopSession current, String task) =>
      _control(current, LinkMethods.stopTask, {'task': task});

  /// Starts the plan [current]'s agent put to the user.
  Future<void> startPlan(DesktopSession current) =>
      _control(current, LinkMethods.startPlan);

  /// Keeps what [current]'s agent changed in the files at [paths] (as the
  /// host names them), all of them when null.
  Future<void> keepChanges(DesktopSession current, [List<String>? paths]) =>
      _control(current, LinkMethods.keep, {'paths': ?paths});

  /// Undoes it.
  Future<void> undoChanges(DesktopSession current, [List<String>? paths]) =>
      _control(current, LinkMethods.undo, {'paths': ?paths});

  /// What going back to [current]'s item [index] (the host's, from the
  /// first it sent) would put back of the files.
  Future<List<RewindFile>> rewindPlan(DesktopSession current, int index) async {
    final reply = await _control(current, LinkMethods.rewindPlan, {
      'index': index,
    });
    final outcomes = RewindOutcome.values.asNameMap();
    return [
      if (reply case {'files': final List<Object?> files})
        for (final file in files)
          if (file case {'name': final String name, 'outcome': final String o}
              when outcomes.containsKey(o))
            RewindFile(name, outcomes[o]!, name: name, created: false),
    ];
  }

  /// Sends [current]'s message at [index] (the host's, from the first it
  /// sent) again as [message], everything after it dropped; with
  /// [revertFiles], what the agent did to the files from it on undone.
  Future<void> edit(
    DesktopSession current,
    int index,
    ComposerMessage message, {
    bool revertFiles = false,
  }) async {
    final images = message.images;
    if (images.isNotEmpty && !current.acceptsImages) {
      throw const LinkRemoteException(
        LinkErrors.unsupported,
        'The linked session does not accept images',
      );
    }
    if (images.fold(0, (sum, image) => sum + image.bytes.length) >
        LinkLimits.sendImages) {
      throw const LinkRemoteException('bad', 'The images are too large');
    }
    await _control(current, LinkMethods.edit, {
      'index': index,
      ..._messageContent(message.text, images),
      if (message.mentions.isNotEmpty) 'mentions': message.mentions,
      if (revertFiles) 'revertFiles': true,
    });
  }

  /// [name] ([size] bytes, as they come in [bytes]) put on the host for
  /// [current]'s agent to read, apart from its project: where it went
  /// there, for a message to name.
  Future<String> upload(
    DesktopSession current,
    String name,
    int size,
    Stream<Uint8List> bytes,
  ) async {
    final project = projectOf(current);
    final peer = _sessionPeer(current);
    if (project == null || !_active!.sessionControls) {
      throw const LinkRemoteException(LinkErrors.unsupported, 'Uploads');
    }
    final reply = await peer.callWithPieces(
      LinkMethods.uploadPieces,
      {'project': project.id, 'name': name},
      size,
      bytes,
      // As long as a large file takes to write there.
      timeout: const Duration(minutes: 2),
    );
    if (reply case {'path': final String path} when path.isNotEmpty) {
      return path;
    }
    throw const FormatException('Invalid upload');
  }

  /// [project]'s files, by their paths from its folder as the host names
  /// them (a workspace's by its folders' names first): listed once a
  /// connection and project, again past a minute, for `@` mentions.
  Future<List<String>> projectPaths(ProjectInfo project) {
    final link = _active;
    final peer = link?.peer;
    if (link == null || peer == null || !supportsControls) {
      return Future.value(const []);
    }
    final kept = link.projectPaths[project.id];
    final now = DateTime.now();
    if (kept != null &&
        identical(kept.peer, peer) &&
        now.difference(kept.at) < const Duration(minutes: 1)) {
      return kept.paths;
    }
    final paths = () async {
      final reply = await peer.call(LinkMethods.files, {'project': project.id});
      return <String>[
        if (reply case {'paths': final List<Object?> paths})
          for (final path in paths)
            if (path is String && path.isNotEmpty) path,
      ];
    }();
    final entry = link.projectPaths[project.id] = (
      peer: peer,
      at: now,
      paths: paths,
    );
    // Not kept when it failed: asked again as the next `@` is typed.
    paths.ignore();
    unawaited(
      paths.then<void>(
        (_) {},
        onError: (Object _) {
          if (identical(link.projectPaths[project.id], entry)) {
            link.projectPaths.remove(project.id);
          }
        },
      ),
    );
    return paths;
  }

  /// Renames the host [hostId]'s conversation [session].
  Future<void> renameSession(String hostId, String session, String title) =>
      _sessionAction(hostId, LinkMethods.rename, {
        'session': session,
        'title': title,
      });

  /// Pins it on the host, or unpins it.
  Future<void> pinSession(String hostId, String session, bool pinned) =>
      _sessionAction(hostId, LinkMethods.pin, {
        'session': session,
        'pinned': pinned,
      });

  /// Archives it on the host: it is no longer listed.
  Future<void> archiveSession(String hostId, String session) =>
      _sessionAction(hostId, LinkMethods.archive, {'session': session});

  /// Deletes it on the host, with its conversation.
  Future<void> deleteSession(String hostId, String session) async {
    await _sessionAction(hostId, LinkMethods.delete, {'session': session});
    _drafts.remove((hostId, session));
  }

  Future<void> _sessionAction(
    String hostId,
    String method,
    Map<String, Object?> params,
  ) async {
    final link = _connections[hostId];
    final peer = link?.peer;
    if (link == null || peer == null || peer.isClosed) {
      throw const LinkClosedException('Host is disconnected');
    }
    if (!link.sessionControls) {
      throw const LinkRemoteException(LinkErrors.unsupported, 'Controls');
    }
    await peer.call(method, params);
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  /// Keep the legacy text/attachments payload. New hosts also receive where
  /// to put each reference (UTF-16 offset in the text and draft image number).
  static Map<String, Object?> _messageContent(
    String text,
    List<ImageAttachment> images,
  ) {
    final numbers = {for (final image in images) ?image.number};
    final refs = <List<int>>[];
    if (numbers.isNotEmpty) {
      final plain = StringBuffer();
      var start = 0;
      for (final match in imageReferencePattern.allMatches(text)) {
        final number = int.tryParse(match[1]!);
        if (number == null || !numbers.contains(number)) continue;
        plain.write(text.substring(start, match.start));
        refs.add([plain.length, number]);
        start = match.end;
      }
      if (refs.isNotEmpty) {
        text = (plain..write(text.substring(start))).toString();
      }
    }
    return {
      'text': text,
      if (refs.isNotEmpty) 'imageRefs': refs,
      if (images.isNotEmpty)
        'images': [
          for (final image in images)
            {
              'data': base64Encode(image.bytes),
              'type': image.mediaType,
              'name': ?image.name,
              if (refs.isNotEmpty) 'n': ?image.number,
            },
        ],
    };
  }

  @override
  void dispose() {
    _disposed = true;
    for (final peer in _pairingPeers) {
      unawaited(peer.close());
    }
    _pairingPeers.clear();
    for (final link in _connections.values) {
      link.detach();
    }
    _connections.clear();
    _drafts.clear();
    _clearSession();
    super.dispose();
  }
}

/// One attachment per wanted host, independent of conversation selection.
class _DesktopConnection {
  _DesktopConnection(this.id);

  final String id;
  LinkConnection? pending;
  LinkPeer? peer;
  LinkState? state;
  int stateRevision = 0;
  bool hasLiveState = false;
  bool get connected => peer?.isClosed == false;
  LinkState? get liveState => connected && hasLiveState ? state : null;
  LinkPathKind path = LinkPathKind.none;
  Object? error;
  bool get unpaired => switch (error) {
    LinkRemoteException(code: LinkErrors.unpaired) => true,
    _ => false,
  };
  bool forgetting = false;
  bool creating = false;
  bool modelChoices = false;
  bool sessionChoices = false;
  bool queueHold = false;
  bool queueActions = false;
  bool chatActions = false;
  bool questionAnswers = false;
  bool filePreview = false;
  bool projectFiles = false;
  bool gitChanges = false;
  bool taskOutput = false;
  bool sessionUsage = false;
  bool sessionControls = false;
  LinkedSessionTools? sessionTools;

  /// [DesktopLink.projectFilesOf], by project: each over the [peer] it was
  /// made with.
  final Map<String, LinkedProjectFiles> projectFileServices = {};

  /// [DesktopLink.projectPaths], by project: when listed, and over which
  /// [peer].
  final Map<String, ({LinkPeer peer, DateTime at, Future<List<String>> paths})>
  projectPaths = {};
  StreamSubscription<LinkEvent>? events;
  StreamSubscription<LinkPath>? paths;
  Timer? retry;
  int attempt = 0;

  void cancelRetry() {
    retry?.cancel();
    retry = null;
  }

  void detach() {
    cancelRetry();
    final old = peer;
    peer = null;
    pending?.close();
    pending = null;
    if (old != null) unawaited(old.close());
    unawaited(events?.cancel());
    unawaited(paths?.cancel());
    events = null;
    paths = null;
    path = LinkPathKind.none;
    hasLiveState = false;
    creating = false;
  }
}

/// A file a linked conversation's agent changed, as the host names it
/// ([wire]: from the project's folder, `/`-separated; a file elsewhere by
/// its full path), at [path] under `/` for the tree that shows it.
class LinkedFileChange extends FileChange {
  const LinkedFileChange({
    required this.wire,
    required super.path,
    required super.added,
    required super.removed,
    super.kind,
    super.binary,
    super.tracked,
    super.conflict,
  });

  final String wire;

  static LinkedFileChange? fromJson(Map<String, Object?> json) {
    if (json case {'path': final String wire} when wire.isNotEmpty) {
      final shown = wire.replaceAll(r'\', '/');
      return LinkedFileChange(
        wire: wire,
        path: shown.startsWith('/') ? shown : '/$shown',
        added: (json['added'] as num?)?.toInt() ?? 0,
        removed: (json['removed'] as num?)?.toInt() ?? 0,
        kind:
            FileChangeKind.values.asNameMap()[json['kind']] ??
            FileChangeKind.modified,
        binary: json['binary'] == true,
        tracked: json['tracked'] != false,
        conflict: json['conflict'] == true,
      );
    }
    return null;
  }
}

class DesktopSession extends ChangeNotifier
    implements ChatFeed, RewindsFiles, StartsPlan {
  DesktopSession(this.id, {this.draftProject, this._link});

  final String id;

  /// What it is asked of through: its host's link.
  final DesktopLink? _link;

  /// The project of a new conversation until the host lists it.
  String? draftProject;
  final List<ChatItem?> _items = [];
  List<ChatItem> _visible = const [];

  /// Where each of [_visible] is among [_items]: as the host counts them.
  List<int> _wireIndexes = const [];
  bool ready = false;
  bool opening = false;
  bool resyncing = false;
  bool hasEarlier = false;

  // Older hosts omit this capability and discard send's images field.
  bool acceptsImages = false;
  List<LinkCommand> commands = const [];
  String? branch;
  String? _readToken;
  String? _lastReadToken;
  String? get pendingReadToken =>
      ready && _readToken != _lastReadToken ? _readToken : null;
  Map<String, Object?>? interaction;
  KernelGoal? goal;
  Map<String, Object?>? _goalWire;

  // A dismissed result stays hidden until the host's goal actually changes.
  void _applyGoal(Map<String, Object?>? wire) {
    if (mapEquals(wire, _goalWire)) return;
    _goalWire = wire;
    goal = null;
    if (wire case {
      'condition': final String condition,
      'state': final String state,
    }) {
      final status = GoalState.values.asNameMap()[state];
      if (status == null) return;
      goal = KernelGoal(
        condition,
        state: status,
        checks: wire['checks'] as int? ?? 0,
        lastReason: wire['reason'] as String?,
        setAt: wire['setAt'] is int
            ? DateTime.fromMillisecondsSinceEpoch(wire['setAt'] as int)
            : null,
        duration: wire['duration'] is int
            ? Duration(milliseconds: wire['duration'] as int)
            : null,
        tokens: wire['tokens'] as int?,
      );
    }
  }

  void dismissGoal() {
    goal = null;
    _link?._changed();
  }

  bool canRun(String command) =>
      _controls &&
      _link!.supportsChatActions &&
      (!isStreaming || canQueue) &&
      commands.any((c) => c.name == command);

  void runCommand(String command, {String? condition}) {
    if (!canRun(command)) return;
    _ask((link) async {
      await link._control(this, LinkMethods.chatCommand, {
        'command': command,
        'condition': ?condition,
      });
    });
  }

  ContextUsage? _context;
  ContextUsage? get context => _context;
  Map<String, Object?>? _quota;
  Map<String, Object?>? get quota => _quota;
  List<LinkChoice> _choices = const [];
  List<LinkTask> commandTasks = const [];
  List<LinkTask> _tasks = const [];

  /// Its background tasks still running (commands, subagents), as its
  /// activity strip shows them.
  List<KernelTask> runningTasks = const [];

  /// The files its agent changed and the user has not kept or undone yet.
  List<LinkedFileChange> changes = const [];
  List<Map<String, Object?>> _wireChanges = const [];
  List<Map<String, Object?>>? _wireQueue;
  List<(String, UserMessageItem)> _queued = const [];
  PlanItem? _awaitingPlan;

  /// What went wrong with what was last asked of the host from its history
  /// (a message edited, a plan started, a subagent stopped), for the view
  /// to tell; cleared as the next is asked.
  Object? failure;

  /// The host's waiting messages, in execution order, separate from history.
  List<(String, UserMessageItem)> get queued => _queued;

  /// Whether the host queues messages sent while its agent works.
  bool get canQueue => _wireQueue != null;

  LinkChoice? choice(String kind) =>
      _choices.where((choice) => choice.kind == kind).firstOrNull;

  /// The suggestions of the agent's last reply since the user wrote (see
  /// [ChatSession.replySuggestions]), and that reply; none while it works
  /// or asks.
  ({AssistantTextItem item, List<String> suggestions})? get suggestedReply {
    if (isStreaming || interaction != null) return null;
    for (var i = itemCount - 1; i >= 0; i--) {
      switch (itemAt(i)) {
        case UserMessageItem():
          return null;
        case final AssistantTextItem text when text.suggestions.isNotEmpty:
          return (item: text, suggestions: text.suggestions);
        default:
      }
    }
    return null;
  }

  /// The subagent [task] runs, and its path for a [SubagentFeed], as
  /// [ChatSession.agentOf] finds it.
  ({AgentItem agent, List<String> path})? agentOf(KernelTask task) {
    final id = task.toolUseId;
    bool matches(AgentItem agent) => id != null
        ? agent.id == id
        : agent.status == CommandStatus.running &&
              agent.description == task.description;
    ({AgentItem agent, List<String> path})? within(
      AgentItem agent,
      List<String> path,
    ) {
      final own = agent.id;
      if (own == null) return null;
      final here = [...path, own];
      if (matches(agent)) return (agent: agent, path: here);
      for (final child in agent.children.reversed) {
        if (child is AgentItem) {
          if (within(child, here) case final found?) return found;
        }
      }
      return null;
    }

    if (id == null && task.kind != KernelTaskKind.agent) return null;
    for (var index = itemCount - 1; index >= 0; index--) {
      if (itemAt(index) case final AgentItem agent) {
        if (within(agent, const []) case final found?) return found;
      }
    }
    return null;
  }

  int get wireCount => _items.length;

  bool get _controls =>
      ready && _link?.session == this && _link?.supportsControls == true;

  void apply(LinkSessionUpdate update) {
    if (update.start < 0 || update.start > _items.length) return;
    _items.replaceRange(
      update.start,
      _items.length,
      update.items.map(ChatCodec.decode),
    );
    _index();
    interaction = update.interaction;
    _choices = update.choices;
    _applyTasks(update.tasks);
    _applyChanges(update.changes);
    _applyGoal(update.goal);
    _context = _decodeContext(update.context);
    _quota = update.quota;
    _applyQueue(update.queued);
    _readToken = update.readToken;
    acceptsImages = update.acceptsImages == true;
    _applyCommands(update.commands);
    branch = update.branch;
    hasEarlier = update.earlier == true;
    ready = true;
    isStreaming = update.live;
    notifyListeners();
  }

  /// [_visible] and where each is among [_items]; the plan awaiting.
  void _index() {
    final visible = <ChatItem>[];
    final indexes = <int>[];
    for (var i = 0; i < _items.length; i++) {
      if (_items[i] case final item?) {
        visible.add(item);
        indexes.add(i);
      }
    }
    _visible = visible;
    _wireIndexes = indexes;
    PlanItem? plan;
    for (var i = visible.length - 1; i >= 0; i--) {
      final item = visible[i];
      if (item is UserMessageItem) break;
      if (item is PlanItem) {
        if (item.status == PlanStatus.awaiting) plan = item;
        break;
      }
    }
    _awaitingPlan = plan;
  }

  void _applyTasks(List<LinkTask> tasks) {
    _tasks = tasks;
    commandTasks = List.unmodifiable(
      tasks.where((task) => task.kind == 'command' && task.id.isNotEmpty),
    );
    final running = [
      for (final task in tasks)
        if (task.status == CommandStatus.running.name && task.id.isNotEmpty)
          task,
    ];
    final kept = runningTasks;
    if (kept.length == running.length &&
        Iterable<int>.generate(running.length).every(
          (i) =>
              kept[i].id == running[i].id &&
              kept[i].description == running[i].description &&
              kept[i].summary == running[i].summary &&
              kept[i].stoppable == running[i].stoppable,
        )) {
      return;
    }
    final kinds = KernelTaskKind.values.asNameMap();
    runningTasks = List.unmodifiable([
      for (final task in running)
        KernelTask(
          id: task.id,
          description: task.description,
          kind: kinds[task.kind] ?? KernelTaskKind.other,
          status: CommandStatus.running,
          startedAt: task.startedAt,
          toolUseId: task.toolUseId,
          stoppable: task.stoppable,
          summary: task.summary,
        ),
    ]);
  }

  void _applyCommands(List<LinkCommand>? wire) {
    // Null is an older host or one with nothing to complete. Every update
    // rebuilds the list, so equal commands keep the one already held.
    final commands = wire ?? const [];
    if (listEquals(commands, this.commands)) return;
    this.commands = List.unmodifiable(commands);
  }

  void _applyChanges(List<Map<String, Object?>> wire) {
    // The same as before on most updates (a reply streaming): kept, for
    // what shows them to see nothing changed.
    bool same(Map<String, Object?> a, Map<String, Object?> b) =>
        a.length == b.length &&
        a.entries.every((entry) => b[entry.key] == entry.value);
    if (wire.length == _wireChanges.length &&
        Iterable<int>.generate(wire.length)
            .every((i) => same(wire[i], _wireChanges[i]))) {
      return;
    }
    _wireChanges = wire;
    changes = List.unmodifiable([
      for (final json in wire) ?LinkedFileChange.fromJson(json),
    ]);
  }

  void _applyQueue(List<Map<String, Object?>>? queue) {
    // The mirror reuses the entries on streaming updates with no queue change.
    if (listEquals(_wireQueue, queue)) return;
    _wireQueue = queue;
    _queued = List.unmodifiable([
      for (final entry in queue ?? const <Map<String, Object?>>[])
        if (entry case {'id': final String id, 'item': final Object item}
            when id.isNotEmpty)
          if (ChatCodec.decode(item) case final UserMessageItem message)
            (
              id,
              entry['held'] == true ? message.copyWith(held: true) : message,
            ),
    ]);
  }

  static ContextUsage? _decodeContext(Map<String, Object?>? json) {
    if (json == null) return null;
    if (json case {'window': final int window, 'used': final int used}
        when window > 0 && used >= 0) {
      return ContextUsage(
        window: window,
        used: used,
        segments: [
          if (json['parts'] case final List<Object?> parts)
            for (final part in parts)
              if (part
                  case {'part': final String label, 'tokens': final int tokens}
                  when tokens > 0)
                ContextSegment(label, tokens),
        ],
        detail: switch (json['compactAt']) {
          final int at when at > 0 => ContextDetail(autoCompactAt: at),
          _ => null,
        },
      );
    }
    return null;
  }

  void prepend(List<Object?> items, bool earlier) {
    _items.insertAll(0, items.map(ChatCodec.decode));
    _index();
    hasEarlier = earlier;
    notifyListeners();
  }

  /// Asks [action] of the host from the history, what went wrong kept in
  /// [failure].
  void _ask(Future<void> Function(DesktopLink link) action) {
    final link = _link;
    if (link == null) return;
    failure = null;
    unawaited(
      Future(() => action(link)).catchError((Object error) {
        if (link.session != this) return;
        failure = error;
        notifyListeners();
        // The view tells it: it listens to the link.
        link._changed();
      }),
    );
  }

  @override
  int get itemCount => _visible.length;

  @override
  ChatItem itemAt(int index) => _visible[index];

  @override
  bool isStreaming = false;

  @override
  bool get isUnprompted => false;

  @override
  bool get canEditMessages => _controls;

  @override
  ({int index, ComposerDraft draft})? editing;

  @override
  Future<List<RewindFile>> rewindPlanAt(int index) async {
    final link = _link;
    if (link == null || index >= _wireIndexes.length || !_controls) {
      return const [];
    }
    try {
      return await link.rewindPlan(this, _wireIndexes[index]);
    } on Object {
      // Nothing to ask (a host before it): the files are left.
      return const [];
    }
  }

  @override
  void editMessage(
    int index,
    ComposerMessage message, {
    UserPlace? from,
    bool revertFiles = false,
  }) {
    if (index >= _wireIndexes.length || message.isEmpty) return;
    final wire = _wireIndexes[index];
    _ask((link) => link.edit(this, wire, message, revertFiles: revertFiles));
  }

  /// None where the host cannot start it from here.
  @override
  PlanItem? get awaitingPlan =>
      _link?.supportsControls == true ? _awaitingPlan : null;

  @override
  bool get canStartPlan => _awaitingPlan != null && !isStreaming && _controls;

  /// Started on the host, in its own words.
  @override
  void startPlan(String text) {
    if (canStartPlan) _ask((link) => link.startPlan(this));
  }

  @override
  VoidCallback? moveToBackgroundAt(int index) => null;

  @override
  VoidCallback? stopAt(int index) {
    if (!_controls || index >= _visible.length) return null;
    final agent = switch (_visible[index]) {
      AgentItem(:final id?, status: CommandStatus.running) => id,
      _ => null,
    };
    if (agent == null) return null;
    final task = _tasks
        .where(
          (task) =>
              task.toolUseId == agent &&
              task.status == CommandStatus.running.name &&
              task.stoppable,
        )
        .firstOrNull;
    if (task == null) return null;
    return () => _ask((link) => link.stopTask(this, task.id));
  }
}
