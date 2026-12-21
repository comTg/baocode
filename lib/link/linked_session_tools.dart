import 'package:bao_link/bao_link.dart';

import '../usage/usage_record.dart';

/// Read-only tools of one followed conversation, over this connection only.
class LinkedSessionTools {
  const LinkedSessionTools(
    this.peer,
    this.session, {
    required this.gitChanges,
    required this.taskOutput,
    this.sessionUsage = false,
  });

  final LinkPeer peer;
  final String session;
  final bool gitChanges;
  final bool taskOutput;
  final bool sessionUsage;

  Future<List<UsageCall>> usage() async {
    final calls = <UsageCall>[];
    // Stop at the initial page's total even if more calls arrive meanwhile.
    int? expected;
    while (true) {
      final reply = await peer.call(LinkMethods.sessionUsage, {
        'session': session,
        'offset': calls.length,
      });
      if (reply case {
        'calls': final List<Object?> rows,
        'total': final int total,
      }) {
        expected ??= total;
        if (total < expected || calls.length + rows.length > total) {
          throw const FormatException('Usage changed during read');
        }
        for (final row in rows.take(expected - calls.length)) {
          final call = UsageCall.fromJson(row);
          if (call == null || call.traceId != null) {
            throw const FormatException('Invalid usage call');
          }
          calls.add(call);
        }
        if (calls.length == expected) return calls;
        if (rows.isNotEmpty) continue;
      }
      throw const FormatException('Invalid usage page');
    }
  }

  Future<int> changeCount() async {
    final reply = await peer.call(LinkMethods.gitStatus, {
      'session': session,
      'countOnly': true,
    });
    if (reply case {'count': final int count}) return count;
    // Older hosts return the full status even for a count request.
    return _repositories(reply)
        .fold<int>(0, (n, repo) => n + repo.changes.length);
  }

  Future<List<LinkedGitRepository>> status() async {
    final reply = await peer.call(LinkMethods.gitStatus, {'session': session});
    return _repositories(reply);
  }

  List<LinkedGitRepository> _repositories(Object? reply) {
    if (reply case {'repositories': final List<Object?> repositories}) {
      return [
        for (final repo in repositories) ?LinkedGitRepository.fromJson(repo),
      ];
    }
    throw const FormatException('Invalid Git status');
  }

  Future<LinkedGitDiff> diff(String repository, LinkedGitChange change) async {
    final reply = await peer.call(LinkMethods.gitDiff, {
      'session': session,
      'repository': repository,
      'path': change.path,
      'group': change.group.name,
    });
    return switch (reply) {
      {'original': final String original, 'modified': final String modified} =>
        LinkedGitText(original, modified),
      {'tooLarge': true} => LinkedGitUnavailable.tooLarge,
      {'binary': true} => LinkedGitUnavailable.binary,
      _ => throw const FormatException('Invalid Git diff'),
    };
  }

  Future<LinkedTaskOutput?> output(String task, {String? have}) async {
    final reply = await peer.call(LinkMethods.desktopTaskOutput, {
      'session': session,
      'task': task,
      'have': ?have,
    });
    return switch (reply) {
      {'revision': final String revision, 'text': final String text} => (
        revision: revision,
        text: text,
        truncated: reply['truncated'] == true,
      ),
      {'revision': final String revision} when revision == have => null,
      _ => throw const FormatException('Invalid task output'),
    };
  }
}

class LinkedGitRepository {
  const LinkedGitRepository({
    required this.id,
    required this.label,
    this.branch,
    this.truncated = false,
    required this.changes,
  });

  static LinkedGitRepository? fromJson(Object? value) => switch (value) {
    {
      'id': final String id,
      'label': final String label,
      'changes': final List<Object?> changes,
    } =>
      LinkedGitRepository(
        id: id,
        label: label,
        branch: value['branch'] is String ? value['branch'] as String : null,
        truncated: value['truncated'] == true,
        changes: [
          for (final entry in changes) ?LinkedGitChange.fromJson(entry),
        ],
      ),
    _ => null,
  };

  final String id;
  final String label;
  final String? branch;
  final bool truncated;
  final List<LinkedGitChange> changes;
}

enum LinkedGitGroup { conflict, staged, unstaged, untracked }

class LinkedGitChange {
  const LinkedGitChange(this.path, this.group, this.status, this.oldPath);

  static LinkedGitChange? fromJson(Object? value) {
    if (value case {
      'path': final String path,
      'group': final String name,
      'status': final String status,
    }) {
      for (final group in LinkedGitGroup.values) {
        if (group.name == name) {
          return LinkedGitChange(
            path,
            group,
            status,
            value['oldPath'] is String ? value['oldPath'] as String : null,
          );
        }
      }
    }
    return null;
  }

  final String path;
  final LinkedGitGroup group;
  final String status;
  final String? oldPath;
}

sealed class LinkedGitDiff {}

class LinkedGitText implements LinkedGitDiff {
  const LinkedGitText(this.original, this.modified);

  final String original;
  final String modified;
}

enum LinkedGitUnavailable implements LinkedGitDiff { binary, tooLarge }

typedef LinkedTaskOutput = ({String revision, String text, bool truncated});
