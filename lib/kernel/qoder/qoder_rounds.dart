import 'package:bao_agent/bao_agent.dart' show SessionStore;

import 'qoder_edition.dart';

abstract interface class ReportsQoderRounds {
  /// The number of prompts sent in this conversation, not model requests.
  /// Null if the kept history has not been read.
  int? qoderRoundCount(QoderEdition edition);
}

/// A round exists once the adapter dispatches an ACP prompt. Retries of the
/// same BaoCode turn, duplicate events and transcript replay count it once.
class QoderRounds {
  static const sessionNote = 'qoder-acp-session';
  static const sentEvent = 'qoder_prompt_sent';

  final _ids = <QoderEdition, Set<String>>{};

  int count(QoderEdition edition) => _ids[edition]?.length ?? 0;

  bool add(String id, QoderEdition edition) =>
      id.isNotEmpty && (_ids[edition] ??= {}).add(id);

  /// Older Qoder transcripts did not tag their prompt rows. The native session
  /// marker (or its assistant rows in a history page) identifies the edition.
  /// A Qoder conversation cannot switch to or from another CLI after sending.
  void restore(List<Map<String, Object?>> entries) {
    final legacy = entries.reversed
        .map(
          (entry) => switch (entry['type']) {
            sessionNote => QoderEdition.ofKernelId(
              entry['kernelId'] ?? QoderEdition.cn.kernelId,
            ),
            'assistant' => QoderEdition.ofKernelId(entry['kernelId']),
            _ => null,
          },
        )
        .nonNulls
        .firstOrNull;
    for (final entry in entries) {
      if (entry case {'type': 'user', 'uuid': final String id}) {
        final edition =
            QoderEdition.ofKernelId(entry['kernelId']) ??
            (entry['kernelId'] == null &&
                    entry['isSidechain'] != true &&
                    SessionStore.isPrompt(entry)
                ? legacy
                : null);
        if (edition != null) add(id, edition);
      }
    }
  }
}
