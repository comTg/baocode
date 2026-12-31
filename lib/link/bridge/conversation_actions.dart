part of '../workspace_bridge.dart';

/// `/btw`, `/fork` and `/mcp` of a paired computer's composer.
extension _ConversationActions on WorkspaceBridge {
  Future<Object?> _conversationAction(
    String method,
    Map<String, Object?> params,
  ) async {
    final thread = _thread(params['session']);
    if (bots?.botAt(thread.project.path) != null) {
      throw const LinkRemoteException(
        LinkErrors.unsupported,
        'A bot works as it does',
      );
    }
    return switch (method) {
      LinkMethods.aside => _aside(thread, params),
      LinkMethods.fork => _forkCopy(thread, params),
      _ => _mcp(thread, params),
    };
  }

  /// [params]' message, if it has one, as it would be sent to [thread], and
  /// whether its agent takes what it carries; the conversation still there
  /// once its pictures are compacted.
  Future<ComposerMessage> _actionMessage(
    AgentThread thread,
    Map<String, Object?> params,
  ) async {
    if (params['text'] is! String? ||
        params['images'] is! List? ||
        params['mentions'] is! List? ||
        params['stashes'] is! List?) {
      throw const LinkRemoteException('bad', 'Not a message');
    }
    final images = await WorkspaceBridge._compacted(
      params['images'],
      numbered: params['imageRefs'] is List,
    );
    if (!identical(_thread(params['session']), thread)) {
      throw const LinkRemoteException(LinkErrors.notFound, 'No agent');
    }
    if (images.isNotEmpty && !thread.session.acceptsImages) {
      throw const LinkRemoteException(
        LinkErrors.unsupported,
        'The agent does not accept images',
      );
    }
    return _message(thread, params, images);
  }

  /// `/btw`, as the composer here does it: asked of [thread] itself while it
  /// has nothing to copy.
  Future<Object?> _aside(
    AgentThread thread,
    Map<String, Object?> params,
  ) async {
    final question = await _actionMessage(thread, params);
    if (question.isEmpty) {
      throw const LinkRemoteException('bad', 'Nothing to ask');
    }
    if (!workspace.canAskBeside(thread)) {
      if (!thread.session.canSend) {
        throw const LinkRemoteException('busy', 'The agent is at work');
      }
      _follows[WorkspaceBridge.idOf(thread)]?.activate();
      thread.session.send(question, from: _from(thread), fromUser: true);
      return {'session': WorkspaceBridge.idOf(thread)};
    }
    final aside = await workspace.askBeside(
      thread,
      question,
      writtenFrom: _from(thread),
    );
    if (aside == null) {
      throw const LinkRemoteException('failed', 'Could not be copied');
    }
    return {'session': WorkspaceBridge.idOf(aside)};
  }

  /// `/fork`, and the fork from the end of the turn item `index` is in.
  Future<Object?> _forkCopy(
    AgentThread thread,
    Map<String, Object?> params,
  ) async {
    final session = thread.session;
    const unforkable = LinkRemoteException(
      LinkErrors.unsupported,
      'This conversation cannot be forked',
    );
    if (thread.id == null || !session.canFork) throw unforkable;
    // Found before the pictures are waited for: the items may move meanwhile,
    // the message the fork ends before does not.
    String? before;
    if (params['index'] case final offset?) {
      final from = _follows[WorkspaceBridge.idOf(thread)]?.from ?? 0;
      if (offset is! int || offset < 0 || from + offset >= session.itemCount) {
        throw const LinkRemoteException(LinkErrors.notFound, 'No item there');
      }
      final cut = session.forkCutAfter(from + offset);
      if (cut == null) throw unforkable;
      before = cut.before;
    }
    final message = await _actionMessage(thread, params);
    final forked = await workspace.fork(
      thread,
      message: message,
      before: before,
      from: _from(thread),
    );
    if (forked == null) {
      throw const LinkRemoteException('failed', 'Could not be copied');
    }
    return {'session': WorkspaceBridge.idOf(forked)};
  }

  /// What the `/mcp` panel does there. Signing in opens a browser, so it is
  /// done on this computer only.
  Future<Object?> _mcp(AgentThread thread, Map<String, Object?> params) async {
    final session = thread.session;
    final servers = session.mcpServers;
    if (servers == null) {
      throw const LinkRemoteException(LinkErrors.unsupported, 'No MCP servers');
    }
    McpServer named() =>
        servers.where((s) => s.name == params['server']).firstOrNull ??
        (throw const LinkRemoteException(LinkErrors.notFound, 'No server'));
    final void Function() act = switch (params['action']) {
      'refresh' => session.refreshMcpServers,
      'enable' || 'disable' => () {
        final server = named();
        session.setMcpServerEnabled(server, params['action'] == 'enable');
      },
      'reconnect' => () => session.reconnectMcpServer(named()),
      _ => throw const LinkRemoteException('bad', 'Unknown action'),
    };
    _follows[WorkspaceBridge.idOf(thread)]?.activate();
    act();
    return null;
  }
}

/// See [LinkSessionUpdate.mcpServers].
List<Map<String, Object?>>? _mcpServersOf(ChatSession session) =>
    switch (session.mcpServers) {
      final servers? => [
        for (final server in servers)
          {
            'name': server.name,
            'status': server.status.name,
            'error': ?server.error,
            'scope': ?server.scope,
            'version': ?server.version,
            if (server.tools.isNotEmpty) 'tools': server.tools,
          },
      ],
      null => null,
    };
