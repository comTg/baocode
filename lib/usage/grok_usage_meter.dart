import 'claude_usage_meter.dart';
import 'usage_record.dart';

/// Grok Build's calls, for the [UsageLedger] as Qoder's are: one call a
/// turn, from its prompt sent to its result, its tokens, its reasoning and
/// its actual USD as Grok reported them.
class GrokUsageMeter extends ClaudeUsageMeter {
  GrokUsageMeter({
    required super.record,
    required super.session,
    required super.provider,
    super.providerName,
    this.effort,
    super.clock,
  }) : _now = clock ?? DateTime.now;

  /// The model's thinking level, where one was picked.
  final String? effort;

  final DateTime Function() _now;
  DateTime? _asked;
  DateTime? _first;
  String? _model;
  double? _lastSpeed;

  /// The finished turn's measured [UsageCall.speed], where it could be told.
  double? get lastTurnSpeed => _lastSpeed;

  @override
  void requested() {
    _asked = _now();
    _first = null;
    _lastSpeed = null;
  }

  @override
  void receive(Map<String, Object?> message) {
    switch (message) {
      case {'type': 'system', 'subtype': 'init', 'model': final String model}:
        _model = model;
      case {
        'type': 'stream_event',
        'event': {
          'type': 'message_start',
          'message': {'model': final String model},
        },
      }:
        _model = model;
      case {'type': 'stream_event', 'event': {'type': 'content_block_delta'}}
          when _first == null:
        _first = _now();
      case {'type': 'result'}:
        _turnEnded(message);
    }
  }

  void _turnEnded(Map<String, Object?> result) {
    final asked = _asked;
    _asked = null;
    if (asked == null) return;
    final cancelled = result['subtype'] == 'cancelled';
    final failed = !cancelled && result['is_error'] == true;
    final rawModel = result['model'];
    final model = rawModel is String && rawModel.isNotEmpty
        ? rawModel
        : _model ?? 'auto';
    final promptAt = switch (result['prompt_at']) {
      final String value => DateTime.tryParse(value),
      _ => null,
    };
    final at = promptAt ?? asked;
    final now = _now();
    final first = _first;
    final firstToken = switch (first) {
      final value? when promptAt != null && value.isBefore(at) => null,
      final value? => value.difference(at),
      null => null,
    };
    final rawUsage = result['usage'];
    final usage = rawUsage is Map ? rawUsage : const {};
    int count(String key) {
      final value = usage[key];
      if (value is! num || !value.isFinite || value < 0) return 0;
      return value.round();
    }

    final input = count('input_tokens');
    final output = count('output_tokens');
    final cacheRead = count('cache_read_input_tokens');
    final cacheWrite = count('cache_creation_input_tokens');
    final reasoning = count('reasoning_tokens');
    final reportedUsd = switch (result['grokCostUsd']) {
      final num value when value.isFinite && value >= 0 => value.toDouble(),
      _ => null,
    };
    final hasTokens =
        input > 0 ||
        output > 0 ||
        cacheRead > 0 ||
        cacheWrite > 0 ||
        reasoning > 0;
    final hasCost = reportedUsd != null && reportedUsd > 0;
    if (!failed && !hasTokens && !hasCost) return;
    final call = UsageCall(
      at: at,
      duration: now.difference(at),
      firstToken: firstToken,
      status: failed
          ? 0
          : cancelled
          ? UsageCall.cancelledStatus
          : 200,
      error: failed ? '${result['result'] ?? 'error'}' : null,
      provider: provider,
      providerName: providerName,
      protocol: 'grok',
      model: model,
      effort: effort,
      session: session(),
      stopReason: failed
          ? null
          : switch (result['stop_reason']) {
              final String value when value.isNotEmpty => value,
              _ => cancelled ? 'cancelled' : 'end_turn',
            },
      input: input,
      output: output,
      cacheRead: cacheRead,
      cacheWrite: cacheWrite,
      reasoning: reasoning,
      reportedUsd: reportedUsd,
    );
    record(call);
    _lastSpeed = call.speed;
  }

  @override
  int? get mainContextTokens => null;

  @override
  void close() {
    _asked = null;
    _first = null;
    _lastSpeed = null;
  }
}
