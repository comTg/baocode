part of '../workspace_bridge.dart';

/// The titles being made, by agent: asked again meanwhile, the same one
/// answers, and the titler is not run twice.
final _titling = Expando<Future<Object?>>();

/// What a conversation's menu on a paired computer does to it here.
extension _SessionMenu on WorkspaceBridge {
  Future<Object?> _menuAction(
    String method,
    Map<String, Object?> params,
  ) async {
    final thread = _thread(params['session']);
    if (bots?.botAt(thread.project.path) != null) {
      throw const LinkRemoteException(LinkErrors.unsupported, 'A bot');
    }
    const bad = LinkRemoteException('bad', 'Not a tag');
    switch (method) {
      case LinkMethods.tag:
        if (params case {
          'tag': final String id,
          'applied': final bool applied,
        }) {
          if (!workspace.threadTags.any((tag) => tag.id == id)) {
            throw const LinkRemoteException(LinkErrors.notFound, 'No tag');
          }
          workspace.setThreadTag(thread, id, applied);
          return null;
        }
        throw bad;
      case LinkMethods.createTag:
        final label = params['label'];
        final color = params['color'];
        // As the desktop's picker takes them.
        if (label is! String ||
            label.trim().characters.length > ThreadTag.maxLabelLength ||
            label.length > ThreadTag.maxLabelLength * 16 ||
            !ThreadTag.palette.contains(color)) {
          throw bad;
        }
        final tag = workspace.createThreadTag(
          label: label,
          color: color as String?,
          attachTo: [thread],
        );
        return {'tag': tag.id};
      case LinkMethods.summarizeTitle:
        return _titling[thread] ??= _summarize(
          thread,
          params['session'],
        ).whenComplete(() => _titling[thread] = null);
    }
    throw const LinkRemoteException(LinkErrors.unsupported, 'Menu');
  }

  /// A title made from what was said in [thread] ([session] to the computer
  /// asking), and given it: not one named by hand meanwhile.
  Future<Object?> _summarize(AgentThread thread, Object? session) async {
    final renamed = thread.manualRenameVersion;
    String? title;
    try {
      title = await workspace.summarizeTitle(thread);
    } on Object {
      title = null;
    }
    // Archived or deleted while it was made: nothing to name.
    if (_disposed || !identical(_thread(session), thread)) {
      throw const LinkRemoteException(LinkErrors.notFound, 'No agent');
    }
    if (thread.manualRenameVersion != renamed) {
      return {'title': thread.localizedTitle(workspace.l10n())};
    }
    if (title != null) workspace.rename(thread, title);
    return {'title': title};
  }
}
