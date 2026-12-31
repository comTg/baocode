part of '../workspace_bridge.dart';

/// The conversations being taken back now: one asked to while it goes back
/// would go back twice, and send twice.
final Expando<bool> _goingBack = Expando('linked going back');

/// A turn run again, and the conversation taken back to before a message,
/// from a paired computer.
extension _MessageActions on WorkspaceBridge {
  Future<Object?> _messageAction(
    String method,
    Map<String, Object?> params,
  ) async {
    final thread = _thread(params['session']);
    final requireIndex = _editTarget(thread, params);
    final session = thread.session;
    const busy = LinkRemoteException('busy', 'The agent is at work');
    if (_goingBack[session] == true) throw busy;
    _goingBack[session] = true;
    try {
      final revertFiles = params['revertFiles'] == true;
      // What the turns did to the files is undone by their review, read
      // once something shows the conversation.
      if (revertFiles) await session.ensureReview();
      final index = requireIndex();
      if (session.isStreaming) throw busy;
      final item = session.itemAt(index) as UserMessageItem;
      // Going back is not undone: only to the message that was meant.
      if (item.queued ||
          item.fromAgent != null ||
          item.text != params['text']) {
        throw const LinkRemoteException(
          LinkErrors.notFound,
          'No message there',
        );
      }
      final retry = method == LinkMethods.retry;
      Map<String, Object?>? message;
      if (retry) {
        if (!_canRunAgain(session, index)) {
          throw const LinkRemoteException('bad', 'Not the turn to run again');
        }
      } else {
        // Refused before it goes back: it could not be given whole, and
        // going back is not undone.
        if (item.images.fold(0, (sum, image) => sum + image.bytes.length) >
            LinkLimits.sendImages) {
          throw const LinkRemoteException(
            'tooLarge',
            'The images are too large',
          );
        }
        message = {
          'text': item.text,
          if (item.images.isNotEmpty)
            'images': ChatCodec.encode(item)['images'],
        };
      }
      _follows[WorkspaceBridge.idOf(thread)]?.activate();
      final taken = await session.rewindToMessage(
        index,
        rewindFiles: revertFiles,
      );
      if (taken == null) {
        throw const LinkRemoteException(
          'bad',
          'The conversation did not go back',
        );
      }
      if (retry && !session.isDisposed) {
        session.send(taken, from: _from(thread));
      }
      return message;
    } finally {
      _goingBack[session] = false;
    }
  }
}

/// Whether the turn the message at [index] began can be run again, as the
/// button here has it: the last, stopped or ended on an error.
bool _canRunAgain(ChatSession session, int index) {
  var failed = session.lastTurnInterrupted;
  for (var i = index + 1; i < session.itemCount; i++) {
    switch (session.itemAt(i)) {
      case UserMessageItem(:final queued, :final fromAgent)
          when queued || fromAgent == null:
        return false;
      case NoticeItem(kind: NoticeKind.error):
        failed = true;
      default:
    }
  }
  return failed;
}
