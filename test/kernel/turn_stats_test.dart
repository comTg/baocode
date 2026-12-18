import 'dart:io';

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/kernel/claude_code/turn_stats.dart';
import 'package:baocode/kernel/claude_code/turn_stats_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('baocode-turns-'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('kept and read back, by session and turn', () async {
    final stats = TurnStatsFiles(dir.path);
    stats.write('s1', 'u1', (
      worked: const Duration(seconds: 58),
      usage: const TurnUsage(
        inputTokens: 395000,
        outputTokens: 1200,
        tokensPerSecond: 203.05,
        costUsd: 0.41,
      ),
    ));
    stats.write('s1', 'u2', (worked: const Duration(seconds: 3), usage: null));
    stats.write('s2', 'u9', (worked: const Duration(seconds: 1), usage: null));
    final read = await stats.read('s1');
    expect(read.keys, ['u1', 'u2']);
    expect(read['u1']!.worked, const Duration(seconds: 58));
    expect(read['u1']!.usage!.totalTokens, 396200);
    expect(read['u1']!.usage!.tokensPerSecond, 203.05);
    expect(read['u1']!.usage!.costUsd, 0.41);
    expect(read['u2']!.usage, isNull);
    expect(await stats.read('none'), isEmpty);
  });

  test('a line cut off is passed over; a turn kept again, the last stands', () {
    final records = TurnStats.decode([
      TurnStats.encode('u1', (worked: const Duration(seconds: 1), usage: null)),
      '{"turn":"u2","workedMs":',
      TurnStats.encode('u1', (worked: const Duration(seconds: 2), usage: null)),
      '',
    ]);
    expect(records.keys, ['u1']);
    expect(records['u1']!.worked, const Duration(seconds: 2));
  });

  test('Qoder Credits are kept with a turn and old records lack them', () {
    final line = TurnStats.encode('u1', (
      worked: const Duration(seconds: 2),
      usage: const TurnUsage(
        inputTokens: 12,
        outputTokens: 3,
        qoderCredits: 0.039638837942857136,
      ),
    ));
    final records = TurnStats.decode([line]);
    expect(
      records['u1']!.usage!.qoderCredits,
      closeTo(0.039638837942857136, 1e-15),
    );
    expect(records['u1']!.usage!.inputTokens, 12);

    final old = TurnStats.decode([
      '{"turn":"u0","workedMs":100,"inputTokens":5,"outputTokens":2}',
    ]);
    expect(old['u0']!.usage!.qoderCredits, isNull);
    final creditsOnly = TurnStats.decode([
      '{"turn":"c0","workedMs":100,"qoderCredits":0.02}',
    ]);
    expect(creditsOnly['c0']!.usage!.qoderCredits, closeTo(0.02, 1e-12));
    expect(creditsOnly['c0']!.usage!.inputTokens, isNull);

    final zeroLine = TurnStats.encode('z0', (
      worked: const Duration(seconds: 1),
      usage: const TurnUsage(inputTokens: 10, outputTokens: 2, qoderCredits: 0),
    ));
    final zero = TurnStats.decode([zeroLine])['z0']!;
    expect(zero.usage!.qoderCredits, 0);
    expect(zero.usage!.qoderCredits, isNotNull);
    final oldZero = TurnStats.decode([
      '{"turn":"z0","workedMs":1000,"inputTokens":10,"outputTokens":2}',
    ])['z0']!;
    expect(oldZero.usage!.qoderCredits, isNull);
  });

  test('merged sub-turns add their Qoder Credits', () {
    final merged = TurnUsage.merge(
      const TurnUsage(inputTokens: 10, qoderCredits: 0.01),
      const TurnUsage(outputTokens: 2, qoderCredits: 0.02),
    )!;
    expect(merged.qoderCredits, closeTo(0.03, 1e-12));
    expect(
      TurnUsage.merge(
        const TurnUsage(qoderCredits: 0.01),
        const TurnUsage(),
      )!.qoderCredits,
      0.01,
    );
    expect(
      TurnUsage.merge(const TurnUsage(), const TurnUsage())!.qoderCredits,
      isNull,
    );
  });

  test('a session id that is no file name is not kept', () async {
    final stats = TurnStatsFiles(dir.path);
    stats.write('../s', 'u1', (
      worked: const Duration(seconds: 1),
      usage: null,
    ));
    expect(dir.listSync(recursive: true), isEmpty);
    expect(await stats.read('../s'), isEmpty);
  });

  test('written by many at once, no line lost or broken', () async {
    // Every session writes from the one isolate: a line each, in one go.
    final writers = [for (var i = 0; i < 4; i++) TurnStatsFiles(dir.path)];
    await Future.wait([
      for (final (w, stats) in writers.indexed)
        () async {
          for (var i = 0; i < 100; i++) {
            stats.write('s', 'w$w-$i', (
              worked: Duration(milliseconds: i),
              usage: TurnUsage(inputTokens: i, outputTokens: w),
            ));
            await Future<void>.delayed(Duration.zero);
          }
        }(),
    ]);
    final lines = File(p.join(dir.path, 's.jsonl')).readAsLinesSync();
    expect(lines, hasLength(400));
    final read = await TurnStatsFiles(dir.path).read('s');
    expect(read, hasLength(400));
    expect(read['w3-99']!.usage!.inputTokens, 99);
  });
}
