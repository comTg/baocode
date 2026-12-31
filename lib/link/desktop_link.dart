import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ui' show Size;

import 'package:bao_link/bao_link.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show TextSelection;

import '../chat/chat_feed.dart';
import '../chat/chat_models.dart';
import '../chat/chat_session.dart';
import '../chat/composer/composer_draft.dart';
import '../chat/review/change_review.dart' show RewindFile, RewindOutcome;
import '../images/picture_bytes.dart';
import '../kernel/kernel_types.dart';
import 'chat_codec.dart';
import 'interaction_codec.dart';
import 'linked_orchestrator_board.dart';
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

  /// Messages the conversation was taken back to before, for the composer
  /// that shows this (or the next to) to put after what is typed.
  final _putBack = <ComposerMessage>[];

  bool get hasPutBack => _putBack.isNotEmpty;

  void putBack(ComposerMessage message) {
    _putBack.add(message);
    notifyListeners();
  }

  /// What was [putBack], no longer waiting.
  List<ComposerMessage> takePutBack() {
    final messages = [..._putBack];
    _putBack.clear();
    return messages;
  }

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

  /// What each host last told, for the list switched to it to show while it
  /// is connected to again. Never written to disk.
  final _lastStates = <String, LinkState>{};

  /// How long a host that was left stays connected, so that going back to it
  /// is at once.
  static const lingerFor = Duration(minutes: 30);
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

  /// A snapshot from this host's current, authenticated connection only; none
  /// of one that was left ([lingerFor]), which is not followed.
  LinkState? stateOf(String id) => switch (_connections[id]) {
    final link? when link.linger == null => link.liveState,
    _ => null,
  };

  /// What this host last told, connected or not.
  LinkState? lastStateOf(String id) => _lastStates[id];

  /// Keep recent inactive drafts within an attachment budget. The open
  /// draft is always kept, even when its content alone exceeds the budget.
  LinkedDraft draftFor(String hostId, String sessionId) {
    final key = (hostId, sessionId);
    final current = _drafts.remove(key) ?? LinkedDraft();
    _drafts.removeWhere(
      (_, draft) => draft.text.isEmpty && !draft.sending && !draft.hasPutBack,
    );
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
    String? listed(String? session) => state?.sessions
        .where((summary) => summary.id == session)
        .firstOrNull
        ?.project;
    final id =
        current.draftProject ??
        listed(current.id) ??
        // A member's, kept off the list, is its coordinator's.
        listed(current.memberOf);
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
        'fast' => _active!.conversationActions,
        _ => false,
      };

  /// Whether the host takes `/btw`, `/fork` and `/mcp`, a turn run again and
  /// the conversation taken back to before a message.
  bool get supportsConversationActions =>
      connected && _active!.conversationActions;

  /// Whether the host shows its orchestrator boards.
  bool get supportsOrchestratorBoard => connected && _active!.orchestratorBoard;

  /// Whether the host [id] takes its conversations' tags and titles.
  bool supportsSessionMenuOn(String id) => switch (_connections[id]) {
    final link? => link.connected && link.sessionMenu,
    null => false,
  };

  /// Whether the host [id] lets its projects be renamed, pinned, given an
  /// icon, archived or taken off its list from here.
  bool supportsProjectMenuOn(String id) => switch (_connections[id]) {
    final link? => link.connected && link.projectMenu,
    null => false,
  };

  /// Whether the host [id] can copy its conversations.
  bool supportsForkOn(String id) => switch (_connections[id]) {
    final link? => link.connected && link.conversationActions,
    null => false,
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
          id: previous.memberOf ?? previous.id,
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
      if (wanted.contains(link.id) || link.forgetting) continue;
      if (link.connected) {
        link.linger ??= Timer(lingerFor, () {
          if (link.forgetting) return;
          _drop(link);
          notifyListeners();
        });
      } else {
        _drop(link);
      }
    }
    for (final id in wanted) {
      final link = _connections.putIfAbsent(id, () => _DesktopConnection(id));
      if (link.linger != null) {
        link.cancelLinger();
        unawaited(_probe(link));
      }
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

  void _drop(_DesktopConnection link) {
    if (_connections[link.id] == link) _connections.remove(link.id);
    link.detach();
  }

  /// Gone back to: its connection may have died unnoticed since (this
  /// computer slept, the network changed), and is then made again.
  Future<void> _probe(_DesktopConnection link) async {
    final peer = link.peer;
    if (peer == null) return;
    try {
      await peer.ping(timeout: const Duration(seconds: 5));
    } on TimeoutException {
      if (link.peer == peer) unawaited(peer.close());
    } on Object {
      // Answered, if not well, or closed already.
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
    _lastStates.remove(id);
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
      ..conversationActions = hello['conversationActions'] == true
      ..sessionMenu = hello['sessionMenu'] == true
      ..orchestratorBoard = hello['orchestratorBoard'] == true
      ..projectMenu = hello['projectMenu'] == true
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
        if (link.linger != null && !link.forgetting) {
          // Left: made again once it is gone back to.
          _drop(link);
          notifyListeners();
          return;
        }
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
    final snapshot = link.state = _lastStates[link.id] = LinkState.fromJson(
      data,
    );
    link.hasLiveState = true;
    link.stateRevision++;
    if (_active == link && session != null) {
      final current = session!;
      if (snapshot.sessions.any((summary) => summary.id == current.id)) {
        current
          ..draftProject = null
          .._unlisted = false;
      } else if (snapshot.sessions.any(
        (summary) => summary.id == current.memberOf,
      )) {
        // A member is off the list: here while its coordinator is on it.
      } else if (!current._unlisted &&
          (current.draftProject == null ||
              !snapshot.projects.any((p) => p.id == current.draftProject))) {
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
        current.orchestratorBoard.sync(
          peer,
          wanted: current.hasOrchestratorBoard && link.orchestratorBoard,
        );
        notifyListeners();
      case LinkEvents.board:
        if (data['board'] case final Map<String, Object?> board) {
          current.orchestratorBoard.receive(peer, board);
        }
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

  /// Opens the conversation of a member of [coordinator]'s orchestration,
  /// from its board.
  void openMember(
    DesktopSession coordinator, {
    required String id,
    required String name,
  }) {
    if (_disposed || session != coordinator) return;
    _selectSession(id, memberOf: coordinator.id, memberName: name);
  }

  /// Whether [current] is a member kept off the host's list: looked at, sent
  /// to, answered and stopped, the rest of it the host's alone.
  bool isHiddenMember(DesktopSession current) =>
      current.memberOf != null &&
      !(state?.sessions.any((summary) => summary.id == current.id) ?? false);

  /// [unlisted]: a copy just made, its host's state not yet with it.
  void _selectSession(
    String id, {
    String? draftProject,
    String? memberOf,
    String? memberName,
    bool unlisted = false,
  }) {
    if (session?.id == id) return;
    if (session case final old?) _unfollow(old);
    _clearSession();
    final current = session = DesktopSession(
      id,
      draftProject: draftProject,
      link: this,
      memberOf: memberOf,
      memberName: memberName,
    ).._unlisted = unlisted;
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

  /// How many pictures are fetched at a time: each is hundreds of KB, and all
  /// asked for at once would each take as long as all.
  static const _picturesAtOnce = 3;
  int _picturesFetched = 0;
  final Queue<Completer<void>> _picturesWaiting = Queue();

  /// A picture an item of [current] came without ([LinkMethods.picture]).
  Future<Uint8List> picture(DesktopSession current, String id) async {
    if (_picturesFetched >= _picturesAtOnce) {
      final turn = Completer<void>();
      _picturesWaiting.add(turn);
      await turn.future;
    } else {
      _picturesFetched++;
    }
    try {
      final reply = await _sessionPeer(current)
          .call(LinkMethods.picture, {'session': current.id, 'picture': id});
      if (reply case {'data': final String data}) return base64Decode(data);
      throw const LinkRemoteException('failed', 'Bad picture');
    } finally {
      // Its place goes to the next.
      if (_picturesWaiting.isEmpty) {
        _picturesFetched--;
      } else {
        _picturesWaiting.removeFirst().complete();
      }
    }
  }

  Future<void> earlier() {
    final current = session;
    if (current == null) return Future.value();
    return current._earlierRead ??= _earlier(current)
        .whenComplete(() => current._earlierRead = null);
  }

  Future<void> _earlier(DesktopSession current) async {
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
    await peer.call(LinkMethods.send, {
      'session': current.id,
      ..._composed(current, message, images, mentions, stashes),
      'id': id,
      'suggest': suggestReplies,
    });
  }

  /// What [current]'s composer holds, as [send], [aside] and [fork] take it,
  /// refused here where its host would not take it.
  Map<String, Object?> _composed(
    DesktopSession current,
    String message,
    List<ImageAttachment> images,
    List<String> mentions,
    List<int> stashes,
  ) {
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
    return {
      ..._messageContent(message, images),
      if (mentions.isNotEmpty && _active!.sessionControls) 'mentions': mentions,
      if (stashes.isNotEmpty) 'stashes': stashes,
    };
  }

  /// [current]'s `/btw`, `/fork` or `/mcp`, where its host takes them.
  Future<Object?> _conversationAction(
    DesktopSession current,
    String method,
    Map<String, Object?> Function() params,
  ) {
    final peer = _sessionPeer(current);
    if (!supportsConversationActions) {
      throw const LinkRemoteException(
        LinkErrors.unsupported,
        'Conversation actions',
      );
    }
    return peer.call(method, {...params(), 'session': current.id});
  }

  /// Asks [text] in a conversation beside [current] (`/btw`), which is left
  /// open as the desktop leaves it: the new one is listed under it.
  Future<void> aside(
    DesktopSession current, {
    String text = '',
    List<ImageAttachment> images = const [],
    List<String> mentions = const [],
    List<int> stashes = const [],
  }) => _conversationAction(
    current,
    LinkMethods.aside,
    () => _composed(current, text, images, mentions, stashes),
  );

  /// Copies [current] on its host (`/fork`) and opens the copy, the message
  /// sent there when there is one. With [index] (the host's, as [edit]'s),
  /// only up to the end of the turn that item is in.
  Future<void> fork(
    DesktopSession current, {
    int? index,
    String text = '',
    List<ImageAttachment> images = const [],
    List<String> mentions = const [],
    List<int> stashes = const [],
  }) async {
    final reply = await _conversationAction(
      current,
      LinkMethods.fork,
      () => {
        'index': ?index,
        ..._composed(current, text, images, mentions, stashes),
      },
    );
    if (reply case {'session': final String id} when id.isNotEmpty) {
      // Left alone once the user has gone elsewhere.
      if (_disposed || session != current) return;
      final listed = state?.sessions.any((s) => s.id == id) ?? false;
      _selectSession(id, unlisted: !listed);
      return;
    }
    throw const LinkClosedException('No conversation returned');
  }

  /// What [current]'s `/mcp` panel does on its host: `refresh`, or `enable`,
  /// `disable` or `reconnect` of [server].
  Future<void> mcp(DesktopSession current, String action, [String? server]) =>
      _conversationAction(
        current,
        LinkMethods.mcp,
        () => {'action': action, 'server': ?server},
      );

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

  /// Stops [current]'s turn under way, its background tasks with it, and
  /// its orchestrator members.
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

  /// A turn run again, or [current] taken back to before a message
  /// ([supportsConversationActions]): [text], what that message says, for
  /// the host to refuse another.
  Future<Object?> _revise(
    DesktopSession current,
    String method,
    int index,
    String text, {
    required bool revertFiles,
  }) {
    final peer = _sessionPeer(current);
    if (!_active!.conversationActions) {
      throw const LinkRemoteException(LinkErrors.unsupported, 'Actions');
    }
    return peer.call(method, {
      'session': current.id,
      'index': index,
      'text': text,
      if (revertFiles) 'revertFiles': true,
    }, const Duration(minutes: 2)); // Files put back may take a while.
  }

  /// Runs the turn of [current]'s message at [index] (the host's, from the
  /// first it sent), which says [text], again.
  Future<void> retry(
    DesktopSession current,
    int index,
    String text, {
    bool revertFiles = false,
  }) => _revise(
    current,
    LinkMethods.retry,
    index,
    text,
    revertFiles: revertFiles,
  );

  /// Drops [current]'s message at [index], which says [text], and all after
  /// it: the message.
  Future<ComposerMessage> rewind(
    DesktopSession current,
    int index,
    String text, {
    bool revertFiles = false,
  }) async {
    final reply = await _revise(
      current,
      LinkMethods.rewind,
      index,
      text,
      revertFiles: revertFiles,
    );
    if (reply case {'text': final String text}) {
      final decoded = ChatCodec.decode({
        't': 'user',
        'text': text,
        'images': reply['images'],
      });
      if (decoded case UserMessageItem(:final images)) {
        return ComposerMessage(text: text, images: images);
      }
    }
    throw const FormatException('Invalid rewound message');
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

  /// Puts the host's tag [tag] on its conversation [session], or takes it
  /// off.
  Future<void> tagSession(
    String hostId,
    String session,
    String tag,
    bool applied,
  ) => _sessionAction(hostId, LinkMethods.tag, {
    'session': session,
    'tag': tag,
    'applied': applied,
  }, offered: (link) => link.sessionMenu);

  /// A new tag on the host, put on [session]: its id.
  Future<String> createTag(
    String hostId,
    String session, {
    required String label,
    String? color,
  }) async {
    final reply = await _sessionAction(hostId, LinkMethods.createTag, {
      'session': session,
      'label': label,
      'color': ?color,
    }, offered: (link) => link.sessionMenu);
    if (reply case {'tag': final String id}) return id;
    throw const LinkClosedException('No tag returned');
  }

  /// Has the host title [session] from what was said in it: the title, or
  /// null when none could be made.
  Future<String?> summarizeSessionTitle(String hostId, String session) async {
    final reply = await _sessionAction(
      hostId,
      LinkMethods.summarizeTitle,
      {'session': session},
      offered: (link) => link.sessionMenu,
      // A model writes it, after the conversation is read.
      timeout: const Duration(minutes: 2),
    );
    return switch (reply) {
      {'title': final String title} => title,
      _ => null,
    };
  }

  /// Copies [session] on the host, and opens the copy.
  Future<void> forkSessionOn(String hostId, String session) async {
    final reply = await _sessionAction(
      hostId,
      LinkMethods.fork,
      {'session': session},
      offered: (link) => link.conversationActions,
      timeout: const Duration(minutes: 1),
    );
    if (reply case {'session': final String id} when id.isNotEmpty) {
      // Listed before it is opened: a conversation the list does not have
      // is closed.
      final link = _connections[hostId];
      if (link?.peer case final peer? when !peer.isClosed) {
        try {
          final state = await peer.call(LinkMethods.state);
          if (link!.peer == peer && state is Map<String, Object?>) {
            _applyState(link, state);
          }
        } on Object {
          // Copied all the same: listed as the host next tells.
        }
      }
      openSessionOn(hostId, id);
      return;
    }
    throw const LinkClosedException('No conversation returned');
  }

  /// Calls the host [hostId]'s project [project] (its id) [name]; after its
  /// folder again when empty.
  Future<void> renameProject(String hostId, String project, String name) =>
      _projectAction(hostId, LinkMethods.renameProject, project, {
        'name': name,
      });

  /// Pins it on the host, or unpins it.
  Future<void> pinProject(String hostId, String project, bool pinned) =>
      _projectAction(hostId, LinkMethods.pinProject, project, {
        'pinned': pinned,
      });

  /// Gives it [icon] (a [ProjectInfo.icon]), or its folder back.
  Future<void> setProjectIcon(
    String hostId,
    String project,
    Map<String, Object?>? icon,
  ) => _projectAction(hostId, LinkMethods.setProjectIcon, project, {
    'icon': ?icon,
  });

  /// Archives its conversations on the host, where it goes off the list
  /// with them.
  Future<void> archiveProject(String hostId, String project) =>
      _projectAction(hostId, LinkMethods.archiveProject, project);

  /// Takes it off the host's list, or puts it back.
  Future<void> hideProject(String hostId, String project, bool hidden) =>
      _projectAction(hostId, LinkMethods.hideProject, project, {
        'hidden': hidden,
      });

  Future<void> _projectAction(
    String hostId,
    String method,
    String project, [
    Map<String, Object?> params = const {},
  ]) => _sessionAction(hostId, method, {
    'project': project,
    ...params,
  }, offered: (link) => link.projectMenu);

  Future<Object?> _sessionAction(
    String hostId,
    String method,
    Map<String, Object?> params, {
    bool Function(_DesktopConnection link)? offered,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final link = _connections[hostId];
    final peer = link?.peer;
    if (link == null || peer == null || peer.isClosed) {
      throw const LinkClosedException('Host is disconnected');
    }
    if (!(offered?.call(link) ?? link.sessionControls)) {
      throw const LinkRemoteException(LinkErrors.unsupported, 'Controls');
    }
    return peer.call(method, params, timeout);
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
    _lastStates.clear();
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
  bool conversationActions = false;
  bool sessionMenu = false;
  bool orchestratorBoard = false;
  bool projectMenu = false;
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

  /// Until it is let go, once left (see [DesktopLink.lingerFor]).
  Timer? linger;

  void cancelLinger() {
    linger?.cancel();
    linger = null;
  }

  void cancelRetry() {
    retry?.cancel();
    retry = null;
  }

  void detach() {
    cancelRetry();
    cancelLinger();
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
    implements
        ChatFeed,
        RewindsFiles,
        StartsPlan,
        RevisesHistory,
        ReadsEarlier {
  DesktopSession(
    this.id, {
    this.draftProject,
    this._link,
    this.memberOf,
    this.memberName,
  }) : _hostId = _link?._activeId;

  final String id;

  /// The conversation whose orchestration it is a member of, and its name
  /// there, when it was opened from that one's board.
  final String? memberOf;
  final String? memberName;

  /// That one's board, here: watched while [hasOrchestratorBoard].
  late final orchestratorBoard = LinkedOrchestratorBoard(id);

  /// The host it is on, for its draft once another is shown.
  final String? _hostId;
  Future<void>? _earlierRead;

  /// What it is asked of through: its host's link.
  final DesktopLink? _link;

  /// The project of a new conversation until the host lists it.
  String? draftProject;

  /// Whether it is a copy its host's state does not list yet.
  bool _unlisted = false;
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

  /// How many of its orchestrator members are at work on its host, its own
  /// turn under way or not.
  int orchestratorMembers = 0;

  /// Whether it has an orchestrator board there to show.
  bool hasOrchestratorBoard = false;

  /// Whether its last turn was stopped or failed.
  @override
  bool lastTurnInterrupted = false;

  /// Whether its host can copy it.
  bool canFork = false;

  /// Its agent's MCP servers; null where it has no such thing, or its host
  /// does not say.
  List<McpServer>? mcpServers;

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
      ready &&
      _link?.session == this &&
      _link?.supportsControls == true &&
      !_link!.isHiddenMember(this);

  @override
  void dispose() {
    orchestratorBoard.dispose();
    super.dispose();
  }

  /// The pictures its items came without, by their ids: the same one each
  /// time an item comes again, not fetched again.
  final Map<String, PictureBytes> _pictures = {};

  ChatItem? _decode(Object? json) =>
      ChatCodec.decode(json, picture: _pictureLeft);

  PictureBytes? _pictureLeft(Map<String, Object?> left) {
    if (left case {'id': final String id, 'size': final int size}) {
      return _pictures[id] ??= PictureBytes.fetched(
        () => switch (_link) {
          final link? => link.picture(this, id),
          null => throw const LinkClosedException('No link'),
        },
        length: size,
        pixelSize: switch (left) {
          {'w': final int width, 'h': final int height}
              when width > 0 && height > 0 =>
            Size(width.toDouble(), height.toDouble()),
          _ => null,
        },
      );
    }
    return null;
  }

  void apply(LinkSessionUpdate update) {
    if (update.start < 0 || update.start > _items.length) return;
    _items.replaceRange(update.start, _items.length, update.items.map(_decode));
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
    orchestratorMembers = update.orchestratorMembers ?? 0;
    hasOrchestratorBoard = update.orchestrator;
    lastTurnInterrupted = update.interrupted;
    canFork = update.canFork;
    mcpServers = _decodeMcpServers(update.mcpServers);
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

  static List<McpServer>? _decodeMcpServers(List<Map<String, Object?>>? wire) =>
      wire == null
      ? null
      : [
          for (final server in wire)
            if (server case {
              'name': final String name,
              'status': final String status,
            })
              if (McpServerStatus.values.asNameMap()[status] case final status?)
                McpServer(
                  name: name,
                  status: status,
                  error: server['error'] as String?,
                  scope: server['scope'] as String?,
                  version: server['version'] as String?,
                  tools: [...?(server['tools'] as List?)?.whereType<String>()],
                ),
        ];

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

  @override
  int prependedCount = 0;

  @override
  bool get hasEarlierToRead =>
      hasEarlier && ready && _link?.session == this && _link!.connected;

  @override
  Future<bool> readEarlier() async {
    final link = _link;
    if (link == null || !hasEarlierToRead) return false;
    final before = wireCount;
    try {
      await link.earlier();
    } on Object {
      return false;
    }
    return wireCount > before;
  }

  void prepend(List<Object?> items, bool earlier) {
    final before = _visible.length;
    _items.insertAll(0, items.map(_decode));
    _index();
    prependedCount += _visible.length - before;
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
    if (link == null || index >= _visible.length || !_controls) {
      return const [];
    }
    try {
      return await _at(_visible[index], (wire) => link.rewindPlan(this, wire));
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
    if (index >= _visible.length || message.isEmpty) return;
    final item = _visible[index];
    _ask(
      (link) => _at(
        item,
        (wire) => link.edit(this, wire, message, revertFiles: revertFiles),
      ),
    );
  }

  @override
  bool get canRewind =>
      _controls && _link!.supportsConversationActions && !isStreaming;

  /// Messages waiting there would follow the turn.
  @override
  bool get canRetry => canRewind && queued.isEmpty;

  /// Where [message] is now, the conversation having gone on: itself, or,
  /// read anew, the one sent at the same moment with the same words.
  int? _whereIs(ChatItem message) {
    for (var i = _visible.length - 1; i >= 0; i--) {
      if (identical(_visible[i], message)) return i;
    }
    if (message is! UserMessageItem || message.sentAt == null) return null;
    final same = [
      for (var i = 0; i < _visible.length; i++)
        if (_visible[i] case UserMessageItem(:final text, :final sentAt)
            when sentAt == message.sentAt && text == message.text)
          i,
    ];
    return same.length == 1 ? same.single : null;
  }

  /// Has [send] ask the host of [item], where it has it, counted from the
  /// first it sent. Earlier turns being read move that there before it is
  /// known here, making it another item: they are waited for, and [send]
  /// asks at once, before more are.
  Future<T> _at<T>(ChatItem item, Future<T> Function(int wire) send) async {
    while (_earlierRead != null) {
      try {
        await _earlierRead;
      } on Object {
        // Nothing moved.
      }
    }
    final at = _whereIs(item);
    if (at == null) {
      throw const LinkRemoteException(LinkErrors.notFound, 'Gone');
    }
    return send(_wireIndexes[at]);
  }

  @override
  int? Function() messageAt(int index) {
    final message = _visible[index];
    return () => _whereIs(message);
  }

  @override
  void retryTurn(
    int index,
    UserMessageItem message, {
    required bool revertFiles,
  }) {
    if (!canRetry) return;
    _ask(
      (link) => _at(
        message,
        (wire) =>
            link.retry(this, wire, message.text, revertFiles: revertFiles),
      ),
    );
  }

  /// What the host turns a rewind down with, before it goes back.
  static const _refusals = {
    LinkErrors.notFound,
    LinkErrors.unsupported,
    LinkErrors.unknown,
    'bad',
    'busy',
    'tooLarge',
  };

  @override
  Future<ComposerMessage?> rewindToMessage(
    int index, {
    bool rewindFiles = false,
  }) async {
    final link = _link;
    if (link == null || !canRewind || index < 0 || index >= _visible.length) {
      return null;
    }
    final item = _visible[index];
    if (item is! UserMessageItem) return null;
    try {
      return await _at(
        item,
        (wire) => link.rewind(this, wire, item.text, revertFiles: rewindFiles),
      );
    } on Object catch (error) {
      if (error is LinkRemoteException && _refusals.contains(error.code)) {
        throw RewindFailure(
          (l10n) => switch (error.code) {
            'tooLarge' => l10n.desktopLinkRewindTooLarge(
              '${LinkLimits.sendImages ~/ (1024 * 1024)} MB',
            ),
            LinkErrors.unsupported => l10n.desktopLinkActionUnsupported,
            _ => l10n.rewindHereFailed,
          },
        );
      }
      // No answer: it may have gone back all the same, its message not to
      // be lost with it.
      putBack(ComposerMessage(text: item.text, images: item.images));
      throw RewindFailure((l10n) => l10n.desktopLinkRewindUnsure);
    }
  }

  @override
  void putBack(ComposerMessage message) {
    final link = _link;
    final host = _hostId;
    if (link == null || host == null) return;
    // Not [DesktopLink.draftFor], which lets other drafts go: the one shown
    // may be another's.
    (link._drafts[(host, id)] ??= LinkedDraft()).putBack(message);
  }

  /// What forks the conversation from the end of the turn item [index] ends
  /// (see [ChatHistoryView.forkAfter]); null where the host cannot.
  VoidCallback? forkAfter(int index) {
    if (!canFork ||
        !_controls ||
        !_link!.supportsConversationActions ||
        index < 0 ||
        index >= _visible.length) {
      return null;
    }
    final item = _visible[index];
    return () {
      if (_forking) return;
      _forking = true;
      _ask((link) async {
        try {
          await _at(item, (wire) => link.fork(this, index: wire));
        } finally {
          _forking = false;
        }
      });
    };
  }

  bool _forking = false;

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
