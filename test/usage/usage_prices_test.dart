import 'package:baocode/usage/usage_ledger.dart';
import 'package:baocode/usage/usage_prices.dart';
import 'package:baocode/usage/usage_query.dart';
import 'package:baocode/usage/usage_record.dart';
import 'package:baocode/usage/usage_skill.dart';
import 'package:baocode/usage/usage_tools.dart';
import 'package:flutter_test/flutter_test.dart';

UsageCall _call(
  DateTime at, {
  String provider = 'gw',
  String model = 'glm-5',
  String session = 's1',
  int input = 1000000,
  int cacheRead = 2000000,
  int cacheWrite = 0,
  int output = 100000,
}) => UsageCall(
  at: at,
  duration: const Duration(seconds: 3),
  firstToken: const Duration(milliseconds: 500),
  status: 200,
  provider: provider,
  providerName: provider.toUpperCase(),
  model: model,
  session: session,
  input: input,
  cacheRead: cacheRead,
  cacheWrite: cacheWrite,
  output: output,
  context: const UsageContext(system: 100, toolResult: 400),
);

void main() {
  final now = DateTime(2026, 11, 1, 15);

  tearDown(() => UsagePrices.current = UsagePrices());

  test('a price costs each kind a million tokens, the cache at the '
      "input's where not given", () {
    const price = ModelPrice(input: 2, output: 8, cacheRead: 0.5);
    // 1M input, 2M read from the cache, 0.1M out.
    expect(price.cost(_call(now)), closeTo(2 + 1 + 0.8, 1e-9));
    const plain = ModelPrice(input: 2, output: 8);
    expect(plain.cost(_call(now, cacheWrite: 1000000)), closeTo(8.8, 1e-9));
    expect(
      ModelPrice.fromJson(const {
        'input': '1.5',
        'output': 6,
        'currency': 'cny',
      }),
      const ModelPrice(input: 1.5, output: 6, currency: 'CNY'),
    );
    expect(ModelPrice.fromJson(const {'input': 1}), isNull);
  });

  test("a model's own upstream's price first, else any upstream's", () {
    final prices = UsagePrices({
      'gw/glm-5': const ModelPrice(input: 4, output: 16, currency: 'CNY'),
      '*/glm-5': const ModelPrice(input: 1, output: 2),
    });
    expect(prices.of('gw', 'glm-5')?.currency, 'CNY');
    expect(prices.of('other', 'glm-5')?.input, 1);
    expect(prices.of('gw', 'gpt-5'), isNull);
    expect(UsagePrices.parseKey('*/glm-5'), (upstream: null, model: 'glm-5'));
    expect(UsagePrices.money(1.234, 'USD'), r'$1.23');
    expect(UsagePrices.money(0.0042, 'CNY'), '¥0.0042');
  });

  test('a summary counts the costs by currency, the unpriced apart', () {
    UsagePrices.current = UsagePrices({
      'gw/glm-5': const ModelPrice(input: 4, output: 16, currency: 'CNY'),
      '*/gpt-5': const ModelPrice(input: 1, output: 10),
    });
    final summary = UsageSummary.of([
      _call(now),
      _call(now, model: 'gpt-5', cacheRead: 0),
      _call(now, model: 'kimi'),
    ], const UsageFilter());
    // glm-5: 4 + 2×4 (the cache at the input's) + 1.6.
    expect(summary.totals.cost.byCurrency['CNY'], closeTo(13.6, 1e-9));
    expect(summary.totals.cost.byCurrency['USD'], closeTo(2, 1e-9));
    expect(summary.totals.cost.unpriced, 1);
    expect(summary.byModel['kimi']!.totals.cost.text, isNull);
  });

  test('a cost in parts by the kind of token, and what the cache saved', () {
    UsagePrices.current = UsagePrices({
      'gw/glm-5': const ModelPrice(input: 2, output: 8, cacheRead: 0.5),
    });
    final summary = UsageSummary.of([
      _call(now),
      _call(now, cacheWrite: 1000000),
    ], const UsageFilter());
    final parts = summary.totals.cost.parts['USD']!;
    expect(parts.input, closeTo(4, 1e-9));
    expect(parts.cacheRead, closeTo(2, 1e-9));
    // Written at the input's: no price of its own.
    expect(parts.cacheWrite, closeTo(2, 1e-9));
    expect(parts.output, closeTo(1.6, 1e-9));
    expect(parts.total, closeTo(summary.totals.cost.byCurrency['USD']!, 1e-9));
    // 4M read at 0.5 in place of 2.
    expect(parts.saved, closeTo(6, 1e-9));
    expect(summary.totals.cost.savedText, r'$6.00');
    expect(
      summary.buckets.fold(
        0.0,
        (sum, b) => sum + (b.totals.cost.parts['USD']?.output ?? 0),
      ),
      closeTo(1.6, 1e-9),
    );
  });

  test(
    'Qoder actual Credits are priced in Credits, apart from token prices',
    () async {
      final prices = UsagePrices(
        {
          'qoder/gemini-3.8-flash': const ModelPrice(
            input: 1000,
            output: 1000,
            currency: 'USD',
          ),
        },
        const {'qoder': UpstreamRate(multiplier: 4, perCall: 5)},
      );
      const credits = 0.039638837942857136;
      final call = UsageCall(
        at: now,
        duration: const Duration(seconds: 3),
        status: 200,
        provider: 'qoder',
        providerName: 'Qoder CN ACP',
        protocol: 'qoder',
        model: 'gemini-3.8-flash',
        session: 's1',
        input: 1392,
        output: 22,
        cacheRead: 2304,
        qoderCredits: credits,
      );
      final price = prices.priceOf(call)!;
      expect(price.currency, 'Credits');
      expect(price.perCall, closeTo(credits, 1e-15));
      expect(price.input, 0);
      expect(price.output, 0);
      expect(price.cost(call), closeTo(credits, 1e-15));
      // The synthetic Credits price is not saved in the price settings.
      expect(prices.all.keys, ['qoder/gemini-3.8-flash']);
      expect(prices.of('qoder', 'gemini-3.8-flash')?.currency, 'USD');
      expect(UsagePrices.money(credits, 'Credits'), '0.0396 Credits');
      expect(UsagePrices.money(1.5, 'Credits'), '1.50 Credits');
      expect(UsagePrices.money(0.005, 'Credits'), '0.005000 Credits');
      expect(UsagePrices.money(0.0042, 'CNY'), '¥0.0042');
    },
  );

  test('Qoder Credits survive kept calls, copies and old records', () {
    const credits = 0.039638837942857136;
    final call = UsageCall(
      at: now,
      duration: const Duration(seconds: 3),
      status: 200,
      provider: 'qoder',
      protocol: 'qoder',
      model: 'gemini-3.8-flash',
      session: 's1',
      qoderCredits: credits,
    );
    final restored = UsageCall.decode(call.encode())!;
    expect(restored.qoderCredits, closeTo(credits, 1e-15));
    expect(call.brief.qoderCredits, closeTo(credits, 1e-15));
    expect(
      call.labeled(sessionTitle: 'Chat').qoderCredits,
      closeTo(credits, 1e-15),
    );
    expect(
      call.withQuota(const {'seven_day': 0.2}, const {}).qoderCredits,
      closeTo(credits, 1e-15),
    );
    final old = call.toJson()..remove('qc');
    expect(
      UsageCall.decode(
        UsageCall(
          at: now,
          duration: const Duration(seconds: 3),
          status: 200,
          provider: 'qoder',
          model: 'gemini-3.8-flash',
        ).encode(),
      )!.qoderCredits,
      isNull,
    );
    expect(UsageCall.fromJson(old)!.qoderCredits, isNull);
  });

  test('reported zero Credits survive records and price as zero Credits, not '
      'dollars', () {
    final prices = UsagePrices({
      'qoder/gemini-3.8-flash': const ModelPrice(
        input: 1000,
        output: 1000,
        currency: 'USD',
      ),
    });
    final call = UsageCall(
      at: now,
      duration: const Duration(seconds: 3),
      status: 200,
      provider: 'qoder',
      providerName: 'Qoder CN ACP',
      protocol: 'qoder',
      model: 'gemini-3.8-flash',
      session: 's1',
      input: 100,
      output: 20,
      qoderCredits: 0,
    );
    expect(call.toJson()['qc'], 0);
    final decoded = UsageCall.decode(call.encode())!;
    expect(decoded.qoderCredits, 0);
    expect(decoded.qoderCredits, isNotNull);
    expect(call.brief.qoderCredits, 0);
    expect(call.labeled(sessionTitle: 'Chat').qoderCredits, 0);
    expect(call.withQuota(const {'seven_day': 0.2}, const {}).qoderCredits, 0);
    final price = prices.priceOf(call)!;
    expect(price.currency, 'Credits');
    expect(price.perCall, 0);
    expect(price.input, 0);
    expect(price.output, 0);
    expect(price.cost(call), 0);
    // The configured USD price stays separate and is never picked for it.
    expect(prices.of('qoder', 'gemini-3.8-flash')?.currency, 'USD');
    final cost = prices.costOf([call]);
    expect(cost.unpriced, 0);
    expect(cost.byCurrency.keys, ['Credits']);
    expect(cost.text, '0.00 Credits');
    final summary = UsageSummary.of([call], const UsageFilter());
    expect(summary.totals.cost.byCurrency['Credits'], 0);
    expect(summary.totals.cost.text, '0.00 Credits');

    final old = call.toJson()..remove('qc');
    expect(UsageCall.fromJson(old)!.qoderCredits, isNull);
  });

  test('cancelled Qoder calls with reported Credits are charged those actual '
      'Credits', () {
    final prices = UsagePrices({
      'qoder/gemini-3.8-flash': const ModelPrice(
        input: 1000,
        output: 1000,
        currency: 'USD',
      ),
    });
    const credits = 0.039638837942857136;
    final cancelled = UsageCall(
      at: now,
      duration: const Duration(seconds: 3),
      status: UsageCall.cancelledStatus,
      provider: 'qoder',
      protocol: 'qoder',
      model: 'gemini-3.8-flash',
      session: 's1',
      input: 100,
      output: 5,
      qoderCredits: credits,
    );
    final price = prices.priceOf(cancelled)!;
    expect(price.currency, 'Credits');
    expect(price.cost(cancelled), closeTo(credits, 1e-15));
    final cost = prices.costOf([cancelled]);
    expect(cost.unpriced, 0);
    expect(cost.text, '0.0396 Credits');
    // Ordinary configured fees still skip cancelled calls.
    const ordinary = ModelPrice(input: 0, output: 0, perCall: 5);
    expect(ordinary.cost(cancelled), 0);
  });

  test(
    'Grok reported USD is priced as actual USD, apart from token prices',
    () async {
      final prices = UsagePrices(
        {
          'grok/grok-4.7-build-fast': const ModelPrice(
            input: 1000,
            output: 1000,
            currency: 'USD',
          ),
        },
        const {'grok': UpstreamRate(multiplier: 4, perCall: 5)},
      );
      const reported = 0.00724744;
      final call = UsageCall(
        at: now,
        duration: const Duration(seconds: 3),
        status: 200,
        provider: 'grok',
        providerName: 'Grok Build',
        protocol: 'grok',
        model: 'grok-4.7-build-fast',
        session: 's1',
        input: 696,
        output: 19,
        cacheRead: 18304,
        reasoning: 18,
        reportedUsd: reported,
      );
      final price = prices.priceOf(call)!;
      expect(price.currency, 'USD');
      expect(price.input, 0);
      expect(price.output, 0);
      expect(price.perCall, closeTo(reported, 1e-15));
      expect(price.actual, isTrue);
      expect(price.cost(call), closeTo(reported, 1e-15));
      expect(
        prices.priceOf(call)!.applied(call).fees,
        closeTo(reported, 1e-15),
      );
      // The synthetic reported price is not saved in the price settings.
      expect(prices.all.keys, ['grok/grok-4.7-build-fast']);
      expect(prices.of('grok', 'grok-4.7-build-fast')?.currency, 'USD');
      expect(prices.of('grok', 'grok-4.7-build-fast')?.actual, isFalse);
      final cost = prices.costOf([call]);
      expect(cost.unpriced, 0);
      expect(cost.byCurrency['USD'], closeTo(reported, 1e-15));
      expect(cost.text, UsagePrices.money(reported, 'USD'));
    },
  );

  test('Grok reported USD survives kept calls, copies and old records', () {
    const reported = 0.00724744;
    final call = UsageCall(
      at: now,
      duration: const Duration(seconds: 3),
      status: 200,
      provider: 'grok',
      protocol: 'grok',
      model: 'grok-4.7-build-fast',
      session: 's1',
      reportedUsd: reported,
    );
    expect(call.toJson()['ru'], closeTo(reported, 1e-15));
    final restored = UsageCall.decode(call.encode())!;
    expect(restored.reportedUsd, closeTo(reported, 1e-15));
    expect(call.brief.reportedUsd, closeTo(reported, 1e-15));
    expect(
      call.labeled(sessionTitle: 'Chat').reportedUsd,
      closeTo(reported, 1e-15),
    );
    expect(
      call.withQuota(const {'seven_day': 0.2}, const {}).reportedUsd,
      closeTo(reported, 1e-15),
    );
    final old = call.toJson()..remove('ru');
    expect(UsageCall.fromJson(old)!.reportedUsd, isNull);
    expect(
      UsageCall.fromJson({...call.toJson(), 'ru': -1})!.reportedUsd,
      isNull,
    );
    expect(
      UsageCall.fromJson({...call.toJson(), 'ru': 'bad'})!.reportedUsd,
      isNull,
    );
  });

  test('reported zero USD survives records and prices as zero USD, not token '
      'rates', () {
    final prices = UsagePrices({
      'grok/grok-4.7-build-fast': const ModelPrice(
        input: 1000,
        output: 1000,
        perCall: 2,
      ),
    });
    final call = UsageCall(
      at: now,
      duration: const Duration(seconds: 3),
      status: 200,
      provider: 'grok',
      providerName: 'Grok Build',
      protocol: 'grok',
      model: 'grok-4.7-build-fast',
      session: 's1',
      input: 100,
      output: 20,
      reportedUsd: 0,
    );
    expect(call.toJson()['ru'], 0);
    final decoded = UsageCall.decode(call.encode())!;
    expect(decoded.reportedUsd, 0);
    expect(decoded.reportedUsd, isNotNull);
    expect(call.brief.reportedUsd, 0);
    expect(call.labeled(sessionTitle: 'Chat').reportedUsd, 0);
    expect(call.withQuota(const {'seven_day': 0.2}, const {}).reportedUsd, 0);
    final price = prices.priceOf(call)!;
    expect(price.currency, 'USD');
    expect(price.input, 0);
    expect(price.output, 0);
    expect(price.perCall, 0);
    expect(price.actual, isTrue);
    expect(price.cost(call), 0);
    expect(prices.of('grok', 'grok-4.7-build-fast')?.currency, 'USD');
    final cost = prices.costOf([call]);
    expect(cost.unpriced, 0);
    expect(cost.byCurrency['USD'], 0);
  });

  test('cancelled and failed Grok calls with reported USD are charged that '
      'actual USD', () {
    final prices = UsagePrices({
      'grok/grok-4.7-build-fast': const ModelPrice(
        input: 1000,
        output: 1000,
        perCall: 2,
      ),
    });
    const reported = 0.00724744;
    UsageCall make(int status, {String? error}) => UsageCall(
      at: now,
      duration: const Duration(seconds: 3),
      status: status,
      error: error,
      provider: 'grok',
      protocol: 'grok',
      model: 'grok-4.7-build-fast',
      session: 's1',
      input: 100,
      output: 5,
      reportedUsd: reported,
    );
    final cancelled = make(UsageCall.cancelledStatus);
    final failed = make(0, error: 'boom');
    for (final call in [cancelled, failed]) {
      final price = prices.priceOf(call)!;
      expect(price.currency, 'USD');
      expect(price.actual, isTrue);
      expect(price.cost(call), closeTo(reported, 1e-15));
    }
    final cost = prices.costOf([cancelled, failed]);
    expect(cost.unpriced, 0);
    expect(cost.byCurrency['USD'], closeTo(reported * 2, 1e-15));
    // Ordinary configured fees still skip cancelled calls.
    const ordinary = ModelPrice(input: 0, output: 0, perCall: 5);
    expect(ordinary.cost(cancelled), 0);
  });

  test(
    'Credits aggregate beside CNY and USD in summaries and reports',
    () async {
      final prices = UsagePrices({
        'gw/glm-5': const ModelPrice(input: 1, output: 2, currency: 'CNY'),
      });
      UsagePrices.current = prices;
      const firstCredits = 0.039638837942857136;
      const secondCredits = 0.03560866777142856;
      final first = UsageCall(
        at: now,
        duration: const Duration(seconds: 3),
        status: 200,
        provider: 'qoder',
        protocol: 'qoder',
        model: 'gemini-3.8-flash',
        session: 's1',
        input: 1392,
        output: 22,
        cacheRead: 2304,
        qoderCredits: firstCredits,
      );
      final second = UsageCall(
        at: now.add(const Duration(minutes: 1)),
        duration: const Duration(seconds: 2),
        status: 200,
        provider: 'qoder',
        protocol: 'qoder',
        model: 'qwen3-coder',
        session: 's2',
        input: 1229,
        output: 23,
        cacheRead: 2496,
        qoderCredits: secondCredits,
      );
      final summary = UsageSummary.of([
        _call(now),
        first,
        second,
      ], const UsageFilter());
      expect(summary.totals.cost.byCurrency['CNY'], closeTo(3.2, 1e-9));
      expect(
        summary.totals.cost.byCurrency['Credits'],
        closeTo(firstCredits + secondCredits, 1e-12),
      );
      expect(summary.totals.cost.unpriced, 0);
      expect(
        summary.byModel['gemini-3.8-flash']!.totals.cost.text,
        '0.0396 Credits',
      );
      expect(
        summary.byModel['qwen3-coder']!.totals.cost.text,
        '0.0356 Credits',
      );
      expect(
        summary.bySession['s2']!.totals.cost.byCurrency['Credits'],
        closeTo(secondCredits, 1e-12),
      );
      expect(summary.totals.cost.text, '¥3.20 + 0.0752 Credits');

      final ledger = UsageLedger(MemoryUsageStorage(), clock: () => now);
      addTearDown(ledger.dispose);
      ledger
        ..record(_call(now))
        ..record(first)
        ..record(second)
        ..flush();
      final report = await UsageTools.reportOf(
        const {'session': 'all'},
        current: null,
        ledger: ledger,
        prices: prices,
        now: now,
      );
      final totals = report['totals']! as Map;
      final cost = totals['cost']! as Map;
      expect(cost['CNY'], closeTo(3.2, 1e-9));
      expect(cost['Credits'], closeTo(0.075248, 1e-6));
      final latest = (report['latestCalls']! as List).first as Map;
      expect(latest['model'], 'qwen3-coder');
      expect(latest['cost'], {'Credits': closeTo(0.035609, 1e-6)});
      expect(latest['pricedBy'], {'fees': closeTo(0.035609, 1e-6)});
    },
  );

  group('the agents\' tools', () {
    late UsageLedger ledger;

    setUp(() {
      ledger = UsageLedger(MemoryUsageStorage(), clock: () => now);
      UsageLedger.titleOf = (session) => 'Title of $session';
      ledger
        ..record(_call(DateTime(2026, 11, 1, 10)))
        ..record(_call(DateTime(2026, 11, 1, 11), session: 's2'))
        ..record(_call(DateTime(2026, 11, 1, 12), model: 'gpt-5'))
        ..flush();
    });

    tearDown(() {
      UsageLedger.titleOf = null;
      ledger.dispose();
    });

    test('report this conversation, another, or all of them', () async {
      final prices = UsagePrices({
        '*/glm-5': const ModelPrice(input: 1, output: 2),
      });
      final mine = await UsageTools.reportOf(
        const {},
        current: 's1',
        ledger: ledger,
        prices: prices,
        now: now,
      );
      expect(mine['title'], 'Title of s1');
      final totals = mine['totals']! as Map;
      expect(totals['calls'], 2);
      expect(totals['avgFirstTokenMs'], 500);
      expect(totals['cost'], {'USD': closeTo(3.2, 1e-9)});
      expect(totals['unpricedCalls'], 1);
      expect(mine['latestContext'], isNotNull);
      expect((mine['latestCalls']! as List).first['model'], 'gpt-5');

      final all = await UsageTools.reportOf(
        const {'session': 'all', 'days': 3},
        current: null,
        ledger: ledger,
        prices: prices,
        now: now,
      );
      expect((all['totals']! as Map)['calls'], 3);
      expect((all['byConversation']! as List), hasLength(2));

      final none = await UsageTools.reportOf(
        const {},
        current: null,
        ledger: ledger,
        prices: prices,
        now: now,
      );
      expect(none['error'], isNotNull);
    });

    test("a Claude plan's limits reported with its calls", () async {
      for (final (hour, week) in [(13, 0.2), (14, 0.25)]) {
        ledger.record(
          UsageCall(
            at: DateTime(2026, 11, 1, hour),
            duration: Duration.zero,
            status: 200,
            provider: 'claude-code',
            model: 'claude-opus-5-5',
            session: 's1',
            input: 1000000,
            quota: {'seven_day': week},
          ),
        );
      }
      ledger.flush();
      final report = await UsageTools.reportOf(
        const {},
        current: 's1',
        ledger: ledger,
        prices: UsagePrices(),
        now: now,
      );
      final limits = report['claudePlanLimits']! as Map;
      expect(limits['seven_day'], {
        'nowPercent': 25,
        'usedPercentInPeriod': 5,
        'peakPercent': 25,
        'resets': 0,
      });
      expect(limits['tokensPerPercentOfWeek'], 200000);
      expect(limits['apiPriceCostPerPercentOfWeek'], {
        'USD': closeTo(0.8, 1e-9),
      });
    });

    test('prices listed with the models called, set and removed', () async {
      final prices = UsagePrices();
      final listed = await UsageTools.pricesOf(
        const {},
        ledger: ledger,
        prices: prices,
        now: now,
      );
      expect([
        for (final m in listed['modelsCalledLast30Days']! as List) m['model'],
      ], unorderedEquals(['glm-5', 'gpt-5']));

      final set = await UsageTools.pricesOf(
        const {
          'set': [
            {
              'model': 'glm-5',
              'upstream': 'gw',
              'input': 4,
              'output': 16,
              'cache_read': 1,
              'currency': 'CNY',
              'source': 'https://example.com/pricing',
            },
            {'model': 'bad'},
          ],
        },
        ledger: ledger,
        prices: prices,
        now: now,
      );
      expect(set['changed'], 1);
      expect(set['errors'], hasLength(1));
      final price = prices.of('gw', 'glm-5')!;
      expect(price.cacheRead, 1);
      expect(price.source, 'https://example.com/pricing');
      expect(price.updated, now);

      await UsageTools.pricesOf(
        const {
          'remove': [
            {'model': 'glm-5', 'upstream': 'gw'},
          ],
        },
        ledger: ledger,
        prices: prices,
        now: now,
      );
      expect(prices.all, isEmpty);
    });
  });

  test("the skill is written where there is none or it is BaoCode's", () {
    final text = UsageSkill.text();
    expect(text, contains('mcp__baocode__usage_report'));
    expect(text, contains('mcp__baocode__model_prices'));
    expect(UsageSkill.stale(null, text), isTrue);
    expect(UsageSkill.stale(text, text), isFalse);
    expect(UsageSkill.stale('${UsageSkill.marker}\nold', text), isTrue);
    expect(UsageSkill.stale('my own skill', text), isFalse);
  });
}
