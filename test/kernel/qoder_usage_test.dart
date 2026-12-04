import 'dart:async';

import 'package:bao_remote/acp.dart' show AcpExit, AcpTransport;
import 'package:baocode/kernel/qoder/qoder_balance.dart';
import 'package:baocode/kernel/qoder/qoder_edition.dart';
import 'package:baocode/kernel/qoder/qoder_rounds.dart';
import 'package:baocode/kernel/qoder/qoder_usage_daemon.dart';
import 'package:flutter_test/flutter_test.dart';

typedef _Json = Map<String, Object?>;

class _Wire implements AcpTransport {
  _Wire(this.reply);

  final _Json? Function(_Json) reply;
  final sent = <_Json>[];
  final _messages = StreamController<_Json>();
  final _exit = Completer<AcpExit>();

  @override
  Stream<_Json> get messages => _messages.stream;
  @override
  Future<AcpExit> get exited => _exit.future;

  @override
  void write(_Json frame) {
    sent.add(frame);
    if (reply(frame['request']! as _Json) case final body?) {
      _messages.add({
        'type': 'control_response',
        'response': {
          'request_id': frame['request_id'],
          'subtype': 'success',
          'response': body,
        },
      });
    }
  }

  @override
  void close() {
    _exit.complete(const AcpExit(0));
    unawaited(_messages.close());
  }
}

const _compatible = {
  'daemon_protocol_version': 2,
  'capabilities': ['multi_session_v2', 'daemon_queries_v1'],
};

void main() {
  test(
    'reads account quota and prices without opening an agent session',
    () async {
      final wire = _Wire(
        (request) => switch (request['type']) {
          'daemon.initialize' => _compatible,
          'daemon.get_usage_info' => {
            'usage': {
              'userQuota': {'remaining': 1.25},
              'addOnQuota': {'remaining': 0},
              'orgResourcePackage': {'remaining': 80},
              'session': {'total_credits': 999},
            },
          },
          'daemon.get_models' => {
            'models': [
              {
                'value': 'fast',
                'modelId': 'fast-native',
                'priceFactor': 0.6,
                'originalPriceFactor': 1,
                'promotion': {'discount_factor': 0.6},
              },
              {'modelId': 'free', 'priceFactor': 0},
              {'modelId': 'unknown', 'originalPriceFactor': 1},
            ],
          },
          _ => fail('unexpected request'),
        },
      );
      final snapshot = QoderAccountSnapshot.fromData(
        await readQoderAccountUsage(wire, token: 'fake-token'),
      )!;
      final requests = wire.sent.map((frame) => frame['request']! as _Json);
      expect(requests.map((frame) => frame['type']), [
        'daemon.initialize',
        'daemon.get_usage_info',
        'daemon.get_models',
      ]);
      expect(requests.first['auth'], {
        'type': 'accessToken',
        'accessToken': 'fake-token',
      });
      expect(
        wire.sent.any((frame) => frame.containsKey('session_id')),
        isFalse,
      );
      expect(snapshot.balance?.plan, 1.25);
      expect(snapshot.balance?.addOn, 0);
      expect(snapshot.balance?.organization, 80);
      expect(snapshot.modelFactors, {
        'fast': 0.6,
        'fast-native': 0.6,
        'free': 0,
      });
      await wire.exited;
    },
  );

  test(
    'an older handshake does not query quota; missing balance is not zero',
    () async {
      final wire = _Wire(
        (_) => {
          'daemon_protocol_version': 2,
          'capabilities': ['multi_session_v2'],
        },
      );
      expect(await readQoderAccountUsage(wire), isNull);
      expect((wire.sent.single['request'] as _Json)['auth'], {
        'type': 'qodercli',
      });
      expect(
        QoderBalance.fromJson({
          'session': {'total_credits': 0},
        }),
        isNull,
      );
      await wire.exited;
    },
  );

  test('an unavailable organization bucket is not an exhausted package', () {
    QoderBalance? parse({required bool available, required int cap}) =>
        QoderBalance.fromJson({
          'userQuota': {'remaining': 7},
          'orgResourcePackage': {
            'available': available,
            'cap': cap,
            'remaining': 0,
          },
        });

    final personal = parse(available: false, cap: -1);
    expect(personal?.plan, 7);
    expect(personal?.organization, isNull);
    expect(parse(available: false, cap: 100)?.organization, 0);
  });

  test('a stalled catalog does not discard an available balance', () async {
    final wire = _Wire(
      (request) => switch (request['type']) {
        'daemon.initialize' => _compatible,
        'daemon.get_usage_info' => {
          'usage': {
            'userQuota': {'remaining': 9},
          },
        },
        _ => null,
      },
    );
    final data = await readQoderAccountUsage(
      wire,
      timeout: const Duration(milliseconds: 40),
    );
    expect(QoderAccountSnapshot.fromData(data)?.balance?.plan, 9);
    expect(data?.models, isNull);
    await wire.exited;
  });

  test(
    'editions cache and refresh independently, deduplicating in-flight work',
    () async {
      final pending = <QoderEdition, Completer<QoderAccountSnapshot?>>{};
      final service = QoderBalanceService(
        (edition) => (pending[edition] = Completer()).future,
      );
      addTearDown(service.dispose);
      final one = service.refresh(QoderEdition.global);
      expect(
        identical(one, service.refresh(QoderEdition.global, force: true)),
        isTrue,
      );
      final two = service.refresh(QoderEdition.cn);
      pending[QoderEdition.global]!.complete(
        const QoderAccountSnapshot(balance: QoderBalance(plan: 8)),
      );
      pending[QoderEdition.cn]!.complete(
        const QoderAccountSnapshot(balance: QoderBalance(plan: 2)),
      );
      await Future.wait([one, two]);
      expect(service.snapshot(QoderEdition.global)?.balance?.plan, 8);
      expect(service.snapshot(QoderEdition.cn)?.balance?.plan, 2);
      final cached = pending[QoderEdition.global];
      await service.refresh(QoderEdition.global);
      expect(pending[QoderEdition.global], same(cached));
      final retry = service.refresh(QoderEdition.global, force: true);
      pending[QoderEdition.global]!.completeError(StateError('unavailable'));
      await retry;
      expect(service.snapshot(QoderEdition.global), isNull);
      expect(service.snapshot(QoderEdition.cn)?.balance?.plan, 2);
    },
  );

  test(
    'restores sent prompts once, including legacy CN and reply-less turns',
    () {
      final rounds = QoderRounds();
      final entries = <_Json>[
        {'type': QoderRounds.sessionNote, 'acpSessionId': 'old-cn'},
        {
          'type': 'user',
          'uuid': 'old',
          'message': {'content': 'old question'},
        },
        {
          'type': 'user',
          'uuid': 'tool',
          'message': {
            'content': [
              {'type': 'tool_result'},
            ],
          },
        },
        {'type': 'user', 'uuid': 'failed', 'kernelId': 'qoder-cn-acp'},
        {'type': 'user', 'uuid': 'other-edition', 'kernelId': 'qoder-acp'},
      ];
      expect(rounds.add('failed', QoderEdition.cn), isTrue);
      rounds.restore(entries);
      rounds.restore(entries);
      expect(rounds.add('old', QoderEdition.cn), isFalse);
      expect(rounds.count(QoderEdition.cn), 2);
      expect(rounds.count(QoderEdition.global), 1);
    },
  );
}
