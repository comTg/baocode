import 'package:baocode/usage/grok_usage_meter.dart';
import 'package:baocode/usage/usage_record.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late DateTime now;
  late List<UsageCall> kept;
  late GrokUsageMeter meter;

  setUp(() {
    now = DateTime(2026, 12, 18, 10);
    kept = [];
    meter = GrokUsageMeter(
      record: (call, {trace}) => kept.add(call),
      session: () => 's1',
      provider: 'grok',
      providerName: 'Grok Build',
      effort: 'high',
      clock: () => now,
    );
  });

  test('a turn: one call, timed, with tokens, reasoning and actual USD', () {
    meter.receive({
      'type': 'system',
      'subtype': 'init',
      'model': 'grok-4.7-build-fast',
    });
    meter.requested();
    now = now.add(const Duration(seconds: 2));
    meter.receive({
      'type': 'stream_event',
      'event': {'type': 'content_block_delta'},
    });
    now = now.add(const Duration(seconds: 8));
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'model': 'grok-4.7-build-fast',
      'stop_reason': 'end_turn',
      'usage': {
        'input_tokens': 696,
        'output_tokens': 19,
        'cache_read_input_tokens': 18304,
        'cache_creation_input_tokens': 0,
        'reasoning_tokens': 18,
      },
      'grokCostUsd': 0.00724744,
    });
    final call = kept.single;
    expect(call.provider, 'grok');
    expect(call.providerName, 'Grok Build');
    expect(call.protocol, 'grok');
    expect(call.model, 'grok-4.7-build-fast');
    expect(call.effort, 'high');
    expect(call.session, 's1');
    expect(call.firstToken, const Duration(seconds: 2));
    expect(call.duration, const Duration(seconds: 10));
    expect(call.stopReason, 'end_turn');
    expect(call.status, 200);
    expect(
      (call.input, call.output, call.cacheRead, call.cacheWrite),
      (696, 19, 18304, 0),
    );
    expect(call.reasoning, 18);
    expect(call.reportedUsd, closeTo(0.00724744, 1e-15));
    expect(call.qoderCredits, isNull);
    expect(call.speed, closeTo(2.375, 1e-9));
    expect(meter.lastTurnSpeed, closeTo(2.375, 1e-9));

    kept.clear();
    meter.requested();
    expect(meter.lastTurnSpeed, isNull);
    now = now.add(const Duration(seconds: 5));
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'input_tokens': 10, 'output_tokens': 4},
    });
    expect(kept.single.firstToken, isNull);
    expect(kept.single.speed, isNull);
    expect(meter.lastTurnSpeed, isNull);
  });

  test('uses prompt_at as the call time and timing base', () {
    final asked = now;
    final promptAt = asked.add(const Duration(milliseconds: 500));
    meter.requested();
    now = promptAt.add(const Duration(seconds: 1));
    meter.receive({
      'type': 'stream_event',
      'event': {'type': 'content_block_delta'},
    });
    now = promptAt.add(const Duration(seconds: 3));
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'prompt_at': promptAt.toUtc().toIso8601String(),
      'usage': {'input_tokens': 10, 'output_tokens': 4},
    });
    final call = kept.single;
    expect(call.at.isAtSameMomentAs(promptAt), isTrue);
    expect(call.duration, const Duration(seconds: 3));
    expect(call.firstToken, const Duration(seconds: 1));
    expect(call.speed, closeTo(2, 1e-9));

    kept.clear();
    final promptAt2 = promptAt.add(const Duration(seconds: 5));
    meter.requested();
    now = promptAt2.subtract(const Duration(milliseconds: 100));
    meter.receive({
      'type': 'stream_event',
      'event': {'type': 'content_block_delta'},
    });
    now = promptAt2.add(const Duration(seconds: 2));
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'prompt_at': promptAt2.toUtc().toIso8601String(),
      'usage': {'input_tokens': 10, 'output_tokens': 4},
    });
    final early = kept.single;
    expect(early.at.isAtSameMomentAs(promptAt2), isTrue);
    expect(early.duration, const Duration(seconds: 2));
    expect(early.firstToken, isNull);
    expect(early.speed, isNull);

    kept.clear();
    meter.requested();
    final fallback = now;
    now = fallback.add(const Duration(seconds: 1));
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'prompt_at': 'not a time',
      'usage': {'input_tokens': 10, 'output_tokens': 4},
    });
    expect(kept.single.at.isAtSameMomentAs(fallback), isTrue);
  });

  test('lastTurnSpeed is null when the turn cannot measure it and clears on '
      'close', () {
    meter.requested();
    now = now.add(const Duration(seconds: 1));
    meter.receive({
      'type': 'stream_event',
      'event': {'type': 'content_block_delta'},
    });
    now = now.add(const Duration(milliseconds: 100));
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'input_tokens': 10, 'output_tokens': 4},
    });
    expect(kept.single.speed, isNull);
    expect(meter.lastTurnSpeed, isNull);

    kept.clear();
    meter.requested();
    now = now.add(const Duration(seconds: 1));
    meter.receive({
      'type': 'stream_event',
      'event': {'type': 'content_block_delta'},
    });
    now = now.add(const Duration(seconds: 2));
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'input_tokens': 10, 'output_tokens': 0},
      'grokCostUsd': 0.01,
    });
    expect(kept.single.output, 0);
    expect(kept.single.speed, isNull);
    expect(meter.lastTurnSpeed, isNull);

    kept.clear();
    meter.requested();
    now = now.add(const Duration(seconds: 1));
    meter.receive({
      'type': 'stream_event',
      'event': {'type': 'content_block_delta'},
    });
    now = now.add(const Duration(seconds: 2));
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'input_tokens': 10, 'output_tokens': 6},
    });
    expect(meter.lastTurnSpeed, closeTo(3, 1e-9));
    meter.close();
    expect(meter.lastTurnSpeed, isNull);
  });

  test('reported USD and reasoning alone are kept with no other tokens', () {
    meter.requested();
    now = now.add(const Duration(seconds: 1));
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {
        'input_tokens': 0,
        'output_tokens': 0,
        'cache_read_input_tokens': 0,
        'cache_creation_input_tokens': 0,
      },
      'grokCostUsd': 0.0125,
    });
    final call = kept.single;
    expect(call.total, 0);
    expect(call.reportedUsd, 0.0125);
    expect(call.model, 'auto');

    kept.clear();
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'reasoning_tokens': 5},
    });
    final reasoningOnly = kept.single;
    expect(reasoningOnly.reasoning, 5);
    expect(reasoningOnly.output, 0);
    expect(reasoningOnly.reportedUsd, isNull);
  });

  test('USD is kept when usage is missing', () {
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'grokCostUsd': 0.05,
    });
    final call = kept.single;
    expect(call.input, 0);
    expect(call.output, 0);
    expect(call.reportedUsd, 0.05);
  });

  test('nothing reported: no success call kept', () {
    meter.requested();
    meter.receive({'type': 'result', 'subtype': 'success', 'is_error': false});
    expect(kept, isEmpty);

    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'input_tokens': 0, 'output_tokens': 0},
      'grokCostUsd': 0,
    });
    expect(kept, isEmpty);
  });

  test('cancelled with reported usage keeps it as cancelled, without it '
      'nothing is kept', () {
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'cancelled',
      'is_error': false,
      'usage': {'input_tokens': 100, 'output_tokens': 2},
      'grokCostUsd': 0.01,
    });
    final call = kept.single;
    expect(call.status, UsageCall.cancelledStatus);
    expect(call.cancelled, isTrue);
    expect(call.failed, isFalse);
    expect(call.error, isNull);
    expect(call.stopReason, 'cancelled');
    expect(call.input, 100);
    expect(call.output, 2);
    expect(call.reportedUsd, 0.01);

    kept.clear();
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'cancelled',
      'is_error': false,
      'usage': {'input_tokens': 10, 'output_tokens': 3},
    });
    expect(kept.single.status, UsageCall.cancelledStatus);
    expect(kept.single.input, 10);
    expect(kept.single.reportedUsd, isNull);

    kept.clear();
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'cancelled',
      'is_error': false,
      'usage': {'input_tokens': 0, 'output_tokens': 0},
      'grokCostUsd': 0,
    });
    expect(kept, isEmpty);

    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'cancelled',
      'is_error': false,
    });
    expect(kept, isEmpty);
  });

  test('actual tokens with reported zero USD keep zero, absent USD stays '
      'absent', () {
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'input_tokens': 10, 'output_tokens': 2},
      'grokCostUsd': 0,
    });
    expect(kept.single.reportedUsd, 0);
    expect(kept.single.status, 200);

    kept.clear();
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'input_tokens': 10, 'output_tokens': 2},
    });
    expect(kept.single.reportedUsd, isNull);
  });

  test('failed keeps reported usage and USD as failed; none reported stays '
      'empty', () {
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'error_during_execution',
      'is_error': true,
      'result': 'quota exhausted',
      'usage': {'input_tokens': 9000, 'output_tokens': 0},
      'grokCostUsd': 0.02,
    });
    final call = kept.single;
    expect(call.status, 0);
    expect(call.error, 'quota exhausted');
    expect(call.input, 9000);
    expect(call.output, 0);
    expect(call.reportedUsd, 0.02);
    expect(call.failed, isTrue);

    kept.clear();
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'error_during_execution',
      'is_error': true,
      'result': 'tokens only',
      'usage': {'input_tokens': 12, 'output_tokens': 3},
    });
    final tokensOnly = kept.single;
    expect(tokensOnly.failed, isTrue);
    expect((tokensOnly.input, tokensOnly.output), (12, 3));
    expect(tokensOnly.reportedUsd, isNull);

    kept.clear();
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'error_during_execution',
      'is_error': true,
      'result': 'boom',
    });
    final empty = kept.single;
    expect(empty.status, 0);
    expect(empty.error, 'boom');
    expect(empty.input, 0);
    expect(empty.output, 0);
    expect(empty.reportedUsd, isNull);
    expect(empty.failed, isTrue);
  });

  test('a duplicate result is not kept twice', () {
    meter.requested();
    final result = {
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'input_tokens': 10, 'output_tokens': 2},
    };
    meter.receive(result);
    meter.receive(result);
    expect(kept, hasLength(1));
  });

  test('malformed tokens and USD are ignored, valid ones kept', () {
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {
        'input_tokens': -5,
        'output_tokens': 7,
        'cache_read_input_tokens': double.nan,
        'cache_creation_input_tokens': 'bad',
        'reasoning_tokens': -2,
      },
      'grokCostUsd': 'bad',
    });
    final call = kept.single;
    expect(call.input, 0);
    expect(call.output, 7);
    expect(call.cacheRead, 0);
    expect(call.cacheWrite, 0);
    expect(call.reasoning, 0);
    expect(call.reportedUsd, isNull);

    kept.clear();
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'input_tokens': double.infinity, 'output_tokens': -1},
      'grokCostUsd': -0.5,
    });
    expect(kept, isEmpty);

    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': 'not a map',
      'grokCostUsd': double.nan,
    });
    expect(kept, isEmpty);
  });

  test('the reported model wins over the init model', () {
    meter.receive({'type': 'system', 'subtype': 'init', 'model': 'init-model'});
    meter.requested();
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'model': 'result-model',
      'usage': {'input_tokens': 1, 'output_tokens': 1},
    });
    expect(kept.single.model, 'result-model');
  });

  test('a streamed message model updates the current model', () {
    meter.receive({'type': 'system', 'subtype': 'init', 'model': 'init-model'});
    meter.requested();
    meter.receive({
      'type': 'stream_event',
      'event': {
        'type': 'message_start',
        'message': {'id': 'm1', 'role': 'assistant', 'model': 'stream-model'},
      },
    });
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'input_tokens': 1, 'output_tokens': 1},
    });
    expect(kept.single.model, 'stream-model');
  });

  test('closed before its result: nothing kept', () {
    meter.requested();
    meter.close();
    meter.receive({
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'usage': {'input_tokens': 10, 'output_tokens': 2},
      'grokCostUsd': 0.01,
    });
    expect(kept, isEmpty);
  });
}
