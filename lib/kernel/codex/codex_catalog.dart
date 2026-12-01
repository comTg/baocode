import 'package:path/path.dart' as p;

import '../../remote/remote_location.dart';
import '../agent_kernel.dart';
import 'codex_client.dart';
import 'codex_process.dart';

/// Lists native Codex sessions with App Server in the user's CLI environment.
class CodexCatalog implements SessionCatalog {
  const CodexCatalog({this._start = startLocalCodex});

  final StartCodex _start;

  @override
  Future<List<ProjectRecord>> projects() async {
    final projects = <String, List<SessionRecord>>{};
    for (final session in await _list()) {
      (projects[session.cwd] ??= []).add(session);
    }
    return [
      for (final entry in projects.entries)
        ProjectRecord(path: entry.key, sessions: entry.value),
    ];
  }

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async {
    if (RemoteLocation.isRemote(cwd)) return const [];
    return _list(cwd: p.normalize(cwd));
  }

  Future<List<SessionRecord>> _list({String? cwd}) async {
    final transport = await _start(null);
    if (transport == null) return const [];
    final client = CodexClient(transport);
    try {
      await client.initialize();
      final sessions = <SessionRecord>[];
      final cursors = <String>{};
      String? cursor;
      do {
        final page = await client.request('thread/list', {
          'limit': 100,
          'sortKey': 'updated_at',
          'sourceKinds': ['cli', 'exec', 'appServer', 'vscode'],
          'modelProviders': <String>[],
          'cwd': ?cwd,
          'cursor': ?cursor,
        });
        for (final raw in page['data'] as List<Object?>) {
          if (raw
              case {
                'id': final String id,
                'cwd': final String path,
                'updatedAt': final int updated,
              }
              when path.isNotEmpty && !RemoteLocation.isRemote(path)) {
            // App Server also tags our own threads as vscode. Its originator
            // is the client name sent during initialization.
            if (raw['source'] == 'vscode' &&
                raw['originator'] != CodexClient.name) {
              continue;
            }
            final title = (raw['name'] as String?)?.trim();
            sessions.add(
              SessionRecord(
                id: id,
                title: title == null || title.isEmpty
                    ? (raw['preview'] as String? ?? '').trim()
                    : title,
                updatedAt: DateTime.fromMillisecondsSinceEpoch(updated * 1000),
                cwd: p.normalize(path),
                path: raw['path'] as String?,
              ),
            );
          }
        }
        cursor = page['nextCursor'] as String?;
      } while (cursor != null && cursors.add(cursor));
      return sessions;
    } finally {
      await client.close();
    }
  }

  @override
  Future<void> delete(String id) async {
    final transport = await _start(null);
    if (transport == null) return;
    final client = CodexClient(transport);
    try {
      await client.initialize();
      await client.request('thread/delete', {'threadId': id});
    } finally {
      await client.close();
    }
  }
}
