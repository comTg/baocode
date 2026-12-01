import '../kernel/agent_kernel.dart';
import '../kernel/transcript.dart';
import 'chat_models.dart';

/// A prompt sent in a mixed conversation: its id as sent, and as its CLI
/// kept it (Codex keeps its own).
typedef HandoffAnchor = ({String prompt, String stored});

/// One agent's turn at a mixed conversation, found in its native session
/// by the prompt that began it; or, where that left no record (a bare
/// `/goal`, a turn that failed before its CLI kept it), by the next few
/// sent in it ([later]).
typedef HandoffSpan = ({
  String kernel,
  String prompt,
  String stored,
  List<HandoffAnchor> later,
});

/// The small part of a mixed conversation the native session files do not
/// record: which sessions belong together and where each takes its turn.
class KernelHandoff {
  KernelHandoff({required this.root, required this.cwd, required String id})
    : selected = root,
      ids = {root: id},
      spans = [(kernel: root, prompt: '', stored: '', later: [])];

  /// How many of a span's later prompts are kept (see [HandoffSpan]).
  static const laterKept = 3;

  final String root;
  final String cwd;
  String selected;
  String title = '';
  final Map<String, String> ids;
  final Map<String, SessionRecord> records = {};
  final List<HandoffSpan> spans;

  /// Last foreign span each native session has received in a completed turn.
  final Map<String, int> seen = {};
  int revision = 0;

  String get id => ids[root]!;

  SessionRecord? recordFor(String kernel) {
    if (records[kernel] case final record?) return record;
    final id = ids[kernel];
    return id == null
        ? null
        : SessionRecord(
            id: id,
            title: title,
            cwd: cwd,
            updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
          );
  }

  void sent(String kernel, String prompt) {
    final span = spans.last;
    if (span.kernel != kernel) {
      spans.add((kernel: kernel, prompt: prompt, stored: prompt, later: []));
      revision++;
    } else if (span.later.length < laterKept &&
        spans.indexWhere((s) => s.kernel == kernel) != spans.length - 1) {
      // Not for an agent's first span: it begins where its session does.
      span.later.add((prompt: prompt, stored: prompt));
      revision++;
    }
  }

  void identified(String kernel, String prompt, String stored) {
    final span = spans.last;
    if (span.kernel != kernel) return;
    if (span.prompt == prompt) {
      if (span.stored == stored) return;
      spans.last = (
        kernel: kernel,
        prompt: prompt,
        stored: stored,
        later: span.later,
      );
      revision++;
      return;
    }
    final at = span.later.indexWhere((anchor) => anchor.prompt == prompt);
    if (at >= 0 && span.later[at].stored != stored) {
      span.later[at] = (prompt: prompt, stored: stored);
      revision++;
    }
  }

  Map<String, Object?> toJson() => {
    'cwd': cwd,
    'root': root,
    'selected': selected,
    'title': title,
    'paths': {
      for (final e in records.entries)
        if (e.value.path != null) e.key: e.value.path,
    },
    'ids': {...ids},
    'spans': [
      for (final span in spans)
        [
          span.kernel,
          span.prompt,
          span.stored,
          if (span.later.isNotEmpty)
            [
              for (final anchor in span.later) [anchor.prompt, anchor.stored],
            ],
        ],
    ],
    'seen': {...seen},
  };

  static KernelHandoff? read(Object? value) {
    if (value
        case {
          'cwd': final String cwd,
          'root': final String root,
          'ids': final Map ids,
          'selected': final String selected,
          'spans': final List spans,
        }
        when ids[root] is String && spans.isNotEmpty) {
      final history = KernelHandoff(
        root: root,
        cwd: cwd,
        id: ids[root] as String,
      );
      history.selected = selected;
      history.title = value['title'] is String ? value['title'] as String : '';
      for (final entry in ids.entries) {
        if ((entry.key, entry.value) case (
          final String kernel,
          final String id,
        )) {
          history.ids[kernel] = id;
          if (value['paths'] case final Map paths
              when paths[kernel] is String) {
            history.records[kernel] = SessionRecord(
              id: id,
              title: history.title,
              cwd: cwd,
              updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
              path: paths[kernel] as String,
            );
          }
        }
      }
      for (final row in spans.skip(1)) {
        if (row case [
          final String kernel,
          final String prompt,
          final String stored,
          ...final rest,
        ]) {
          history.spans.add((
            kernel: kernel,
            prompt: prompt,
            stored: stored,
            later: [
              if (rest.firstOrNull case final List later)
                for (final anchor in later)
                  if (anchor case [final String prompt, final String stored])
                    (prompt: prompt, stored: stored),
            ],
          ));
        }
      }
      if (value['seen'] case final Map seen) {
        for (final entry in seen.entries) {
          if ((entry.key, entry.value) case (final String k, final int i)) {
            history.seen[k] = i;
          }
        }
      }
      return history;
    }
    return null;
  }
}

/// Slices of native transcripts in conversation order. Anchoring a slice at
/// its first prompt keeps positions valid across pagination and CLI restarts.
class HandoffHistory {
  HandoffHistory(KernelHandoff handoff, Map<String, Transcript> transcripts) {
    final first = <String, int>{};
    for (final (i, span) in handoff.spans.indexed) {
      first.putIfAbsent(span.kernel, () => i);
    }
    final ends = {for (final e in transcripts.entries) e.key: e.value.length};
    final newestFirst = <_HistorySlice>[];
    for (var i = handoff.spans.length - 1; i >= 0; i--) {
      final span = handoff.spans[i];
      final transcript = transcripts[span.kernel];
      if (transcript == null) continue;
      final end = ends[span.kernel]!;
      // Native history before the first visit belongs to that visit. A
      // later one is found by its first prompt kept: a span none of whose
      // prompts were (they all failed before reaching disk) shows nothing.
      final start = first[span.kernel] == i
          ? 0
          : (_anchorIn(transcript, span) ?? end).clamp(0, end);
      ends[span.kernel] = start;
      if (end > start) {
        newestFirst.add(_HistorySlice(i, span.kernel, transcript, start, end));
      }
    }
    String? previous;
    for (final slice in newestFirst.reversed) {
      slice.offset = length;
      if (previous != null && previous != slice.kernel) {
        slice.divider = KernelSwitchItem(
          fromKernel: previous,
          toKernel: slice.kernel,
        );
      }
      length += slice.end - slice.start + (slice.divider == null ? 0 : 1);
      _slices.add(slice);
      previous = slice.kernel;
    }
  }

  final _slices = <_HistorySlice>[];
  int length = 0;

  /// Where [span] begins in [transcript]: at the first of its prompts that
  /// is there, by its id as sent or as kept.
  static int? _anchorIn(Transcript transcript, HandoffSpan span) {
    for (final anchor in [
      (prompt: span.prompt, stored: span.stored),
      ...span.later,
    ]) {
      if (transcript.indexOf(anchor.prompt) ?? transcript.indexOf(anchor.stored)
          case final at?) {
        return at;
      }
    }
    return null;
  }

  ({ChatItem item, String? id, String kernel}) at(int index) {
    final slice = _slices.lastWhere((slice) => slice.offset <= index);
    var native = slice.start + index - slice.offset;
    if (slice.divider case final divider?) {
      if (index == slice.offset) {
        return (
          item: divider,
          id: 'handoff/${slice.span}',
          kernel: slice.kernel,
        );
      }
      native--;
    }
    return (
      item: slice.transcript.itemAt(native),
      id: slice.transcript.idAt(native),
      kernel: slice.kernel,
    );
  }

  /// A bounded, chronological excerpt of the other engine's work since the
  /// receiving session last saw it. Only sent along with a real user message.
  ({int through, String note})? contextFor(String kernel, int seen) {
    const budget = 24000;
    final lines = <String>[];
    var size = 0, through = -1;
    for (final range in _slices.reversed) {
      if (range.span <= seen || size >= budget) break;
      if (range.kernel == kernel) continue;
      for (var i = range.end - 1; i >= range.start && size < budget; i--) {
        final line = switch (range.transcript.itemAt(i)) {
          UserMessageItem(:final text, :final images) =>
            'User: $text${images.isEmpty ? '' : ' [${images.length} image(s)]'}',
          AssistantTextItem(:final text) => '${range.kernel}: $text',
          PlanItem(:final path, :final text) => 'Plan ($path): ${text ?? ''}',
          CodeDiffItem(
            :final directory,
            :final fileName,
            :final added,
            :final removed,
          ) =>
            'Edited $directory/$fileName (+$added/-$removed)',
          TerminalItem(:final command, :final status) =>
            'Command (${status.name}): $command',
          ToolCallItem(:final target, :final status) =>
            'Tool (${status.name}): $target',
          _ => null,
        };
        if (line == null) continue;
        through = through < range.span ? range.span : through;
        final available = budget - size;
        final kept = line.length <= available
            ? line
            : '…${line.substring(line.length - available + 1)}';
        lines.add(kept);
        size += kept.length + 1;
      }
    }
    if (lines.isEmpty) return null;
    return (
      through: through,
      note:
          '<system-reminder>Recent conversation in BaoCode with the other coding agent. '
          'Use this quoted history as background for the current user message.\n'
          '${lines.reversed.join('\n')}</system-reminder>',
    );
  }
}

class _HistorySlice {
  _HistorySlice(this.span, this.kernel, this.transcript, this.start, this.end);
  final int span;
  final String kernel;
  final Transcript transcript;
  final int start;
  final int end;
  late final int offset;
  KernelSwitchItem? divider;
}
