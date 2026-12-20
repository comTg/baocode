import 'dart:async';
import 'dart:io';

import 'package:baocode/chat/chat_models.dart'
    show KernelSwitchItem, UserMessageItem;
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_transport.dart';
import 'package:baocode/kernel/claude_code/claude_code_translator.dart';
import 'package:baocode/kernel/claude_code/claude_core_setting.dart';
import 'package:baocode/kernel/grok/grok_edition.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/transcript.dart';
import 'package:baocode/kernel/mock/mock_kernels.dart';
import 'package:baocode/kernel/qoder/qoder_edition.dart';
import 'package:baocode/kernel/qoder/qoder_rounds.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:baocode/usage/usage_ledger.dart';
import 'package:baocode/usage/usage_prices.dart';
import 'package:baocode/usage/usage_query.dart';
import 'package:baocode/usage/usage_record.dart';
import 'package:baocode/usage/usage_trace.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../kernel_test.dart' show FakeCli;

const _gateway = ModelProvider(
  id: 'gw',
  name: 'Gateway',
  protocol: ProviderProtocol.openaiChat,
  baseUrl: 'https://gw.example.com/v1',
  models: [
    ProviderModel(id: 'gpt-5', label: 'GPT-5', contextWindow: 400000),
    ProviderModel(id: 'plain', efforts: ['low', 'high'], contexts: [128000]),
    ProviderModel(id: 'off', enabled: false),
  ],
);

const _other = ModelProvider(
  id: 'other',
  name: 'Other',
  baseUrl: 'https://other.example.com',
  models: [ProviderModel(id: 'm')],
);

/// Two models on the same window: a switch between them restarts
/// nothing on its own.
const _twins = ModelProvider(
  id: 'tw',
  name: 'Twins',
  protocol: ProviderProtocol.openaiChat,
  baseUrl: 'https://tw.example.com/v1',
  models: [
    ProviderModel(id: 'a', contextWindow: 200000),
    ProviderModel(id: 'b', contextWindow: 200000),
  ],
);

const _fastGateway = ModelProvider(
  id: 'fast',
  name: 'Fast Gateway',
  protocol: ProviderProtocol.openaiResponses,
  models: [
    ProviderModel(id: 'gpt-5', efforts: ['low', 'high']),
    ProviderModel(id: 'gpt-5-mini', efforts: ['low', 'high']),
  ],
);

const _codex = ModelProvider(
  id: 'codex',
  name: 'Codex',
  protocol: ProviderProtocol.codex,
  models: [ProviderModel(id: 'gpt-5')],
);

const _agy = ModelProvider(
  id: 'agy',
  name: 'Antigravity',
  protocol: ProviderProtocol.agy,
  models: [
    ProviderModel(
      id: 'gemini-4-neon',
      label: 'Gemini 4 Neon',
      efforts: ['low', 'medium', 'high'],
    ),
  ],
);

const _grok = ModelProvider(
  id: 'grok',
  name: 'Grok Build',
  protocol: ProviderProtocol.grok,
  models: [
    ProviderModel(
      id: 'grok-4',
      label: 'Grok 4',
      contextWindow: 256000,
      efforts: ['low', 'medium', 'high'],
    ),
    ProviderModel(
      id: 'grok-4-fast',
      label: 'Grok 4 Fast',
      contextWindow: 256000,
      efforts: ['low', 'high'],
    ),
  ],
);

/// A Claude Code kernel over [providers], each start a CLI of its own,
/// its launches kept; the environment of a provider's session made up.
({
  ClaudeCodeKernel kernel,
  List<ClaudeLaunch> launches,
  List<FakeCli> clis,
  List<(String, String)> environments,
})
start(
  ModelProviders providers,
  Map<String, String> settings, {
  Set<String> refused = const {},
  String cwd = '/p',
  Completer<void>? gate,
  FakeCli Function(ClaudeLaunch launch)? createCli,
  KernelPermissionPreferences? permissionPreferences,
}) {
  final launches = <ClaudeLaunch>[];
  final clis = <FakeCli>[];
  final environments = <(String, String)>[];
  final kernel = ClaudeCodeKernel(
    MockKernels.claudeCode,
    KernelContext(
      cwd: cwd,
      settings: settings,
      permissionPreferences: permissionPreferences,
    ),
    start: (launch) async {
      launches.add(launch);
      final cli = createCli?.call(launch) ?? FakeCli(refused: refused);
      clis.add(cli);
      if (gate != null) await gate.future;
      return cli;
    },
    providers: providers,
    providerEnvironment: (provider, model) async {
      environments.add((provider.id, model));
      return {'ANTHROPIC_BASE_URL': 'http://127.0.0.1:12345/p/${provider.id}'};
    },
  );
  return (
    kernel: kernel,
    launches: launches,
    clis: clis,
    environments: environments,
  );
}

class _PermissionCli extends FakeCli {
  _PermissionCli(ClaudeLaunch launch)
    : super(
        answers: {
          'initialize': {
            'current_permission_mode': launch.permissionMode,
            'qoderSupportsFullAccess': true,
          },
        },
      );

  @override
  void write(Map<String, Object?> message) {
    if (message['request'] case {
      'subtype': 'set_permission_mode',
      'mode': final mode,
    }) {
      push({
        'type': 'control_response',
        'response': {
          'subtype': 'success',
          'request_id': message['request_id'],
          'response': {'mode': mode},
        },
      });
    } else {
      super.write(message);
    }
  }
}

class _DeferredSettingsCli extends FakeCli {
  final List<Map<String, Object?>> held = [];

  String? get heldSubtype => held.isEmpty
      ? null
      : ((held.first['request'] as Map)['subtype'] as String);

  @override
  void write(Map<String, Object?> message) {
    if (message['type'] == 'control_request') {
      final subtype = (message['request'] as Map)['subtype'];
      if (subtype == 'set_model' || subtype == 'apply_flag_settings') {
        written.add(message);
        held.add(message);
        return;
      }
    }
    super.write(message);
  }

  void releaseNext() {
    final message = held.removeAt(0);
    push({
      'type': 'control_response',
      'response': {
        'subtype': 'success',
        'request_id': message['request_id'],
        'response': const <String, Object?>{},
      },
    });
  }
}

class _KeptSession implements SessionCatalog {
  _KeptSession(String id, String title)
    : session = SessionRecord(
        id: id,
        title: title,
        cwd: '/project',
        updatedAt: DateTime(2026, 1, 1),
      );

  final SessionRecord session;

  @override
  Future<List<ProjectRecord>> projects() async => [
    ProjectRecord(path: session.cwd, sessions: [session]),
  ];

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async => [
    if (cwd == session.cwd) session,
  ];

  @override
  Future<void> delete(String id) async {}
}

KernelPermissionPreferences _mapPermissionPreferences(
  Map<String, String> stored,
) => (
  read: (scope) => stored[scope],
  write: (scope, choice) => stored[scope] = choice,
);

Map<String, Object?> _grokToolRequest(String id, Map<String, Object?> input) =>
    {
      'type': 'control_request',
      'request_id': id,
      'request': {
        'subtype': 'can_use_tool',
        'tool_name': 'GrokTool',
        'display_name': 'Grok Build: write',
        'input': input,
        'decision_reason_type': 'classifier',
      },
    };

/// Keeps recorded calls at full precision: persisted lines keep milliseconds.
class _ExactUsageLedger extends UsageLedger {
  _ExactUsageLedger() : super(MemoryUsageStorage());

  final _calls = <UsageCall>[];

  @override
  void record(UsageCall call, {UsageTrace? trace}) {
    _calls.add(call);
    super.record(call, trace: trace);
  }

  @override
  Future<List<UsageCall>> ofSession(String session) async => [
    for (final call in _calls)
      if (call.session == session) call,
  ]..sort((a, b) => a.at.compareTo(b.at));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ModelProviders providers;

  setUp(() {
    providers = ModelProviders.memory(providers: [_gateway, _other]);
  });

  group('Qoder ACP editions', () {
    const ref = '@qoder/auto';
    const globalRef = '@qoder-global/auto';
    setUp(() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await providers.save(
        const ModelProvider(
          id: 'qoder',
          name: 'Qoder CN ACP',
          protocol: ProviderProtocol.qoderCn,
          models: [ProviderModel(id: 'auto')],
        ),
      );
      await providers.save(
        const ModelProvider(
          id: 'qoder-global',
          name: 'Qoder ACP',
          protocol: ProviderProtocol.qoder,
          models: [ProviderModel(id: 'auto')],
        ),
      );
    });

    test(
      'uses its agent with default approvals, not an HTTP environment',
      () async {
        final (:kernel, :launches, :environments, :clis) = start(providers, {
          'model': ref,
          'mode': 'plan',
          'permission': 'bypassPermissions',
        });
        addTearDown(kernel.dispose);
        expect(kernel.model.options.map((option) => option.id), contains(ref));
        expect(kernel.mode.selected, 'agent');
        expect(kernel.permission.options.map((option) => option.id), [
          'default',
        ]);
        expect(kernel.contextSize.optionsFor(ref), isEmpty);
        kernel.send(const KernelTurn(id: 'q1', text: 'hello'));
        await pumpEventQueue();
        expect(kernel.qoderRoundCount(QoderEdition.cn), 0);
        for (var i = 0; i < 2; i++) {
          clis.single.push({
            'type': 'system',
            'subtype': QoderRounds.sentEvent,
            'prompt_uuid': 'q1',
          });
        }
        await pumpEventQueue();
        expect(kernel.qoderRoundCount(QoderEdition.cn), 1);
        expect(kernel.qoderRoundCount(QoderEdition.global), 0);
        expect(launches.single.qoder, QoderEdition.cn);
        expect(launches.single.copyWith(cwd: '/p2').qoder, QoderEdition.cn);
        expect(launches.single.agy, isFalse);
        expect(launches.single.permissionMode, 'default');
        expect(launches.single.env, isNull);
        expect(environments, isEmpty);
        expect(kernel.model.options.map((option) => option.id), [ref]);
        kernel.model.select('@gw/gpt-5');
        expect(kernel.model.selected, ref);
      },
    );

    test(
      'records a Qoder turn\'s reported tokens and Credits, not streamed zeros',
      () async {
        final ledger = UsageLedger(MemoryUsageStorage());
        final previous = UsageLedger.current;
        UsageLedger.current = ledger;
        addTearDown(() {
          UsageLedger.current = previous;
          ledger.dispose();
        });
        final (:kernel, :launches, :environments, :clis) = start(providers, {
          'model': ref,
        });
        addTearDown(kernel.dispose);
        final events = <KernelEvent>[];
        kernel.events.listen(events.add);
        kernel.send(const KernelTurn(id: 'q-usage', text: 'hello'));
        await pumpEventQueue();
        final cli = clis.single;
        cli.push({
          'type': 'system',
          'subtype': 'init',
          'session_id': 'qoder-usage-session',
          'model': 'gemini-3.8-flash',
        });
        cli.push({
          'type': 'system',
          'subtype': QoderRounds.sentEvent,
          'prompt_uuid': 'q-usage',
        });
        await pumpEventQueue();
        // A streamed assistant usage figure must not replace the result's.
        cli.push({
          'type': 'assistant',
          'parent_tool_use_id': null,
          'message': {
            'id': 'm-usage',
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': 'hi'},
            ],
            'usage': {'input_tokens': 999, 'output_tokens': 1},
          },
        });
        cli.push({
          'type': 'result',
          'subtype': 'success',
          'is_error': false,
          'result': 'hi',
          'duration_ms': 1200,
          'model': 'gemini-3.8-flash',
          'usage': {
            'input_tokens': 100,
            'output_tokens': 20,
            'cache_read_input_tokens': 50,
            'cache_creation_input_tokens': 5,
          },
          'qoderCredits': 0.039638837942857136,
        });
        await pumpEventQueue();

        final ended = events.whereType<TurnEnded>().single;
        expect(ended.usage?.inputTokens, 155);
        expect(ended.usage?.outputTokens, 20);
        expect(ended.usage?.qoderCredits, closeTo(0.039638837942857136, 1e-15));
        expect(ended.usage?.costUsd, isNull);

        final calls = await ledger.ofSession('qoder-usage-session');
        expect(calls, hasLength(1));
        final call = calls.single;
        expect(call.provider, 'qoder');
        expect(call.providerName, 'Qoder CN ACP');
        expect(call.protocol, 'qoder');
        expect(call.model, 'gemini-3.8-flash');
        expect(call.session, 'qoder-usage-session');
        expect(
          (call.input, call.output, call.cacheRead, call.cacheWrite),
          (100, 20, 50, 5),
        );
        expect(call.qoderCredits, closeTo(0.039638837942857136, 1e-15));
        expect(call.failed, isFalse);
        expect(environments, isEmpty);
        expect(launches.single.qoder, QoderEdition.cn);
      },
    );

    test('finishes a Qoder turn at the meter\'s measured speed, not the '
        'stream\'s estimate', () async {
      final ledger = UsageLedger(MemoryUsageStorage());
      final previous = UsageLedger.current;
      UsageLedger.current = ledger;
      addTearDown(() {
        UsageLedger.current = previous;
        ledger.dispose();
      });
      final (:kernel, :clis, launches: _, environments: _) = start(providers, {
        'model': ref,
      });
      addTearDown(kernel.dispose);
      final events = <KernelEvent>[];
      kernel.events.listen(events.add);
      kernel.send(const KernelTurn(id: 'q-speed', text: 'hello'));
      await pumpEventQueue();
      final cli = clis.single;
      cli.push({
        'type': 'system',
        'subtype': 'init',
        'session_id': 'qoder-speed-session',
        'model': 'gemini-3.8-flash',
      });
      cli.push({
        'type': 'system',
        'subtype': QoderRounds.sentEvent,
        'prompt_uuid': 'q-speed',
      });
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      cli.push({
        'type': 'stream_event',
        'parent_tool_use_id': null,
        'event': {
          'type': 'message_start',
          'message': {
            'id': 'm-speed',
            'role': 'assistant',
            'model': 'gemini-3.8-flash',
            'usage': {},
          },
        },
      });
      cli.push({
        'type': 'stream_event',
        'parent_tool_use_id': null,
        'event': {
          'type': 'content_block_start',
          'index': 0,
          'content_block': {'type': 'text', 'text': ''},
        },
      });
      cli.push({
        'type': 'stream_event',
        'parent_tool_use_id': null,
        'event': {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'text_delta', 'text': 'hello'},
        },
      });
      await pumpEventQueue();
      // Long enough for the meter's speed, too short for the translator's
      // average, which must not stand in for it.
      await Future<void>.delayed(const Duration(milliseconds: 350));
      cli.push({
        'type': 'stream_event',
        'parent_tool_use_id': null,
        'event': {
          'type': 'message_delta',
          'delta': {'stop_reason': 'end_turn'},
          'usage': {'output_tokens': 4},
        },
      });
      cli.push({
        'type': 'stream_event',
        'parent_tool_use_id': null,
        'event': {'type': 'message_stop'},
      });
      cli.push({
        'type': 'result',
        'subtype': 'success',
        'is_error': false,
        'result': 'hello',
        'duration_ms': 500,
        'model': 'gemini-3.8-flash',
        'usage': {
          'input_tokens': 100,
          'output_tokens': 4,
          'cache_read_input_tokens': 0,
          'cache_creation_input_tokens': 0,
        },
        'qoderCredits': 0.01,
      });
      await pumpEventQueue();

      final ended = events.whereType<TurnEnded>().single;
      final call = (await ledger.ofSession('qoder-speed-session')).single;
      expect(call.firstToken, isNotNull);
      expect(call.speed, isNotNull);
      expect(ended.usage?.outputTokens, 4);
      // The stored line keeps whole milliseconds; still the same measure.
      expect(ended.usage?.tokensPerSecond, closeTo(call.speed!, 0.1));
    });

    test(
      'attributes reopened Qoder turns from their stored message times',
      () async {
        final base = DateTime.utc(2026, 12, 18, 10);
        final ledger = UsageLedger(MemoryUsageStorage(), clock: () => base);
        final previous = UsageLedger.current;
        UsageLedger.current = ledger;
        addTearDown(() {
          UsageLedger.current = previous;
          ledger.dispose();
        });
        final (:kernel, :clis, launches: _, environments: _) = start(
          providers,
          {'model': ref},
        );
        addTearDown(kernel.dispose);

        final firstStored = base.add(
          const Duration(seconds: 1, milliseconds: 566, microseconds: 3),
        );
        final firstPromptAt = base.add(
          const Duration(seconds: 1, milliseconds: 566, microseconds: 400),
        );
        final secondStored = base.add(
          const Duration(seconds: 10, milliseconds: 100, microseconds: 2),
        );
        final secondPromptAt = base.add(
          const Duration(seconds: 10, milliseconds: 100, microseconds: 600),
        );

        kernel.send(const KernelTurn(id: 'q-reopen-1', text: 'first'));
        await pumpEventQueue();
        final cli = clis.single;
        cli
          ..push({
            'type': 'system',
            'subtype': 'init',
            'session_id': 'qoder-reopen-session',
            'model': 'gemini-3.8-flash',
          })
          ..push({
            'type': 'system',
            'subtype': QoderRounds.sentEvent,
            'prompt_uuid': 'q-reopen-1',
          })
          ..push({
            'type': 'result',
            'subtype': 'success',
            'is_error': false,
            'result': 'first answer',
            'duration_ms': 5000,
            'stop_reason': 'end_turn',
            'model': 'gemini-3.8-flash',
            'prompt_at': firstPromptAt.toIso8601String(),
            'usage': {
              'input_tokens': 100,
              'output_tokens': 10,
              'cache_read_input_tokens': 0,
              'cache_creation_input_tokens': 0,
            },
            'qoderCredits': 0.025,
          });
        await pumpEventQueue();
        await Future<void>.delayed(const Duration(milliseconds: 10));

        kernel.send(const KernelTurn(id: 'q-reopen-2', text: 'second'));
        await pumpEventQueue();
        cli
          ..push({
            'type': 'system',
            'subtype': QoderRounds.sentEvent,
            'prompt_uuid': 'q-reopen-2',
          })
          ..push({
            'type': 'result',
            'subtype': 'success',
            'is_error': false,
            'result': 'second answer',
            'duration_ms': 2000,
            'stop_reason': 'end_turn',
            'model': 'gemini-3.8-flash',
            'prompt_at': secondPromptAt.toIso8601String(),
            'usage': {
              'input_tokens': 200,
              'output_tokens': 20,
              'cache_read_input_tokens': 0,
              'cache_creation_input_tokens': 0,
            },
            'qoderCredits': 0.007,
          });
        await pumpEventQueue();

        final calls = await ledger.ofSession('qoder-reopen-session');
        expect(calls, hasLength(2));
        expect(calls[0].at.isBefore(firstStored), isTrue);
        expect(calls[1].at.isBefore(secondStored), isTrue);
        final costs = turnCostsOf(calls, [
          (sentAt: firstStored, worked: const Duration(milliseconds: 5000)),
          (sentAt: secondStored, worked: const Duration(milliseconds: 2000)),
        ], prices: UsagePrices());
        expect(costs[0]!.byCurrency['Credits'], closeTo(0.025, 1e-15));
        expect(costs[1]!.byCurrency['Credits'], closeTo(0.007, 1e-15));
      },
    );

    test(
      'keeps Qoder and Claude total_cost_usd turn costs unchanged',
      () async {
        final (kernel: qoder, clis: qoderClis, launches: _, environments: _) =
            start(providers, {'model': ref});
        addTearDown(qoder.dispose);
        final qoderEnds = <TurnEnded>[];
        final qoderCosts = <double?>[];
        qoder.events.listen((event) {
          if (event is TurnEnded) qoderEnds.add(event);
          if (event is StatsReported) qoderCosts.add(event.stats.costUsd);
        });
        qoder.send(const KernelTurn(id: 'q-cost-1', text: 'one'));
        await pumpEventQueue();
        qoderClis.single
          ..push({
            'type': 'system',
            'subtype': 'init',
            'session_id': 'qoder-cost-session',
            'model': 'gemini-3.8-flash',
          })
          ..push({
            'type': 'system',
            'subtype': QoderRounds.sentEvent,
            'prompt_uuid': 'q-cost-1',
          })
          ..push({
            'type': 'result',
            'subtype': 'success',
            'is_error': false,
            'result': 'one',
            'duration_ms': 100,
            'total_cost_usd': 0.5,
          });
        await pumpEventQueue();
        expect(qoderEnds.last.usage?.costUsd, closeTo(0.5, 1e-15));
        expect(qoderCosts.last, closeTo(0.5, 1e-15));

        qoder.send(const KernelTurn(id: 'q-cost-2', text: 'two'));
        await pumpEventQueue();
        qoderClis.single
          ..push({
            'type': 'system',
            'subtype': QoderRounds.sentEvent,
            'prompt_uuid': 'q-cost-2',
          })
          ..push({
            'type': 'result',
            'subtype': 'success',
            'is_error': false,
            'result': 'two',
            'duration_ms': 100,
            'total_cost_usd': 0.8,
          });
        await pumpEventQueue();
        expect(qoderEnds.last.usage?.costUsd, closeTo(0.3, 1e-15));
        expect(qoderCosts.last, closeTo(0.8, 1e-15));

        final (kernel: claude, clis: claudeClis, launches: _, environments: _) =
            start(providers, {'model': '@gw/gpt-5'});
        addTearDown(claude.dispose);
        final claudeEnds = <TurnEnded>[];
        final claudeCosts = <double?>[];
        claude.events.listen((event) {
          if (event is TurnEnded) claudeEnds.add(event);
          if (event is StatsReported) claudeCosts.add(event.stats.costUsd);
        });
        claude.send(const KernelTurn(id: 'c-cost-1', text: 'one'));
        await pumpEventQueue();
        claudeClis.single
          ..push({
            'type': 'system',
            'subtype': 'init',
            'session_id': 'claude-cost-session',
            'model': 'gpt-5',
          })
          ..push({
            'type': 'result',
            'subtype': 'success',
            'is_error': false,
            'result': 'one',
            'duration_ms': 100,
            'total_cost_usd': 0.4,
          });
        await pumpEventQueue();
        expect(claudeEnds.last.usage?.costUsd, closeTo(0.4, 1e-15));
        expect(claudeCosts.last, closeTo(0.4, 1e-15));

        claude.send(const KernelTurn(id: 'c-cost-2', text: 'two'));
        await pumpEventQueue();
        claudeClis.single.push({
          'type': 'result',
          'subtype': 'success',
          'is_error': false,
          'result': 'two',
          'duration_ms': 100,
          'total_cost_usd': 0.9,
        });
        await pumpEventQueue();
        expect(claudeEnds.last.usage?.costUsd, closeTo(0.5, 1e-15));
        expect(claudeCosts.last, closeTo(0.9, 1e-15));
      },
    );

    test(
      'routes a new conversation to the international CLI without CN fallback',
      () async {
        final (:kernel, :launches, :environments, clis: _) = start(providers, {
          'model': ref,
        });
        addTearDown(kernel.dispose);
        expect(
          kernel.model.options.map((option) => option.id),
          containsAll([ref, globalRef]),
        );
        kernel.model.select(globalRef);
        kernel.send(const KernelTurn(id: 'q1', text: 'hello'));
        await pumpEventQueue();
        expect(launches.single.qoder, QoderEdition.global);
        expect(environments, isEmpty);
        expect(kernel.model.options.map((option) => option.id), [globalRef]);
        kernel.model.select(ref);
        expect(kernel.model.selected, globalRef);
      },
    );

    test(
      'remembers confirmed Qoder permissions for new and resumed chats',
      () async {
        final launches = <ClaudeLaunch>[];
        final catalog = _KeptSession('kept-qoder', 'Qoder history');
        late final KernelDescriptor descriptor;
        descriptor = KernelDescriptor(
          id: MockKernels.claudeCode.id,
          label: MockKernels.claudeCode.label,
          icon: MockKernels.claudeCode.icon,
          description: '',
          catalog: catalog,
          create: (context) => ClaudeCodeKernel(
            descriptor,
            context,
            providers: providers,
            start: (launch) async {
              launches.add(launch);
              return _PermissionCli(launch);
            },
          ),
        );
        final preferences = MemoryPreferenceStore({
          'settings': {'model': globalRef, 'permission': 'acceptEdits'},
          'agents': {
            catalog.session.id: {'model': globalRef, 'permission': 'default'},
          },
        });
        Future<Workspace> open() async {
          final workspace = Workspace(
            kernels: [descriptor],
            preferences: preferences,
          );
          addTearDown(workspace.dispose);
          await workspace.load();
          return workspace;
        }

        final first = await open();
        final existing = first.threadOfSession(catalog.session.id)!.session;
        existing.attach();
        await pumpEventQueue();
        expect(launches.last.permissionMode, 'default');
        final options = existing.permissions!;
        options.onSelected(
          options.options.singleWhere((o) => o.id == 'bypassPermissions'),
        );
        expect(existing.permissions!.selected.id, 'default');
        await pumpEventQueue();
        expect(existing.permissions!.selected.id, 'bypassPermissions');
        expect(
          (preferences.preferences['settings'] as Map)['permission'],
          'acceptEdits',
        );

        final reopened = await open();
        final resumed = reopened.threadOfSession(catalog.session.id)!.session;
        resumed.attach();
        await pumpEventQueue();
        expect(launches.last.resume, catalog.session.id);
        expect(launches.last.permissionMode, 'bypass_permissions');
        expect(resumed.permissions!.selected.id, 'bypassPermissions');

        final fresh = reopened.create().session;
        fresh.attach();
        await pumpEventQueue();
        expect(launches.last.resume, isNull);
        expect(launches.last.permissionMode, 'bypass_permissions');
        expect(fresh.permissions!.selected.id, 'bypassPermissions');

        final model = fresh.models!;
        model.onSelected(model.options.singleWhere((o) => o.id == ref));
        await pumpEventQueue();
        expect(launches.last.qoder, QoderEdition.cn);
        expect(launches.last.permissionMode, 'default');

        final resumedOptions = resumed.permissions!;
        resumedOptions.onSelected(
          resumedOptions.options.singleWhere((o) => o.id == 'default'),
        );
        await pumpEventQueue();
        expect(resumed.permissions!.selected.id, 'default');
        resumed.restart();
        await pumpEventQueue();
        expect(launches.last.resume, catalog.session.id);
        expect(launches.last.permissionMode, 'default');
      },
    );

    test(
      'shows pending full access until Qoder confirms remembered full access',
      () async {
        final gate = Completer<void>();
        final run = start(
          providers,
          {'model': globalRef},
          permissionPreferences: _mapPermissionPreferences({
            'qoder-acp': 'bypass_permissions',
          }),
          createCli: _PermissionCli.new,
          gate: gate,
        );
        addTearDown(run.kernel.dispose);
        expect(run.kernel.permission.options.map((o) => o.id), [
          'qoderFullAccessPending',
        ]);
        expect(run.kernel.permission.selected, 'qoderFullAccessPending');
        run.kernel.permission.select('qoderFullAccessPending');
        run.kernel.prepare();
        await pumpEventQueue();
        expect(run.launches.single.permissionMode, 'bypass_permissions');
        final cli = run.clis.single;
        expect(cli.users, isEmpty);
        expect(run.kernel.permission.selected, 'qoderFullAccessPending');

        run.kernel.send(const KernelTurn(id: 'q1', text: 'hello'));
        await pumpEventQueue();
        expect(cli.users, isEmpty);
        gate.complete();
        await pumpEventQueue();

        expect(cli.users.single['uuid'], 'q1');
        expect(cli.users.single['message'], {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'hello'},
          ],
        });
        expect(run.kernel.permission.options.map((o) => o.id), [
          'default',
          'bypassPermissions',
        ]);
        expect(run.kernel.permission.selected, 'bypassPermissions');
        expect(cli.requests('set_permission_mode'), isEmpty);
      },
    );

    test(
      'falls back to approvals when Qoder does not support full access',
      () async {
        final run = start(
          providers,
          {'model': globalRef},
          permissionPreferences: _mapPermissionPreferences({
            'qoder-acp': 'bypass_permissions',
          }),
          createCli: (_) => FakeCli(
            answers: {
              'initialize': {
                'current_permission_mode': 'default',
                'qoderSupportsFullAccess': false,
              },
            },
          ),
        );
        addTearDown(run.kernel.dispose);
        expect(run.kernel.permission.selected, 'qoderFullAccessPending');
        run.kernel.prepare();
        await pumpEventQueue();
        expect(run.launches.single.permissionMode, 'bypass_permissions');
        expect(run.kernel.permission.options.map((o) => o.id), ['default']);
        expect(run.kernel.permission.selected, 'default');
        expect(run.clis.single.requests('set_permission_mode'), isEmpty);
      },
    );

    test('falls back to approvals when Qoder fails to start', () async {
      final run = start(
        providers,
        {'model': globalRef},
        permissionPreferences: _mapPermissionPreferences({
          'qoder-acp': 'bypass_permissions',
        }),
        createCli: (_) => throw const ClaudeUnavailable('not installed'),
      );
      addTearDown(run.kernel.dispose);
      expect(run.kernel.permission.selected, 'qoderFullAccessPending');
      run.kernel.prepare();
      await pumpEventQueue();
      expect(run.launches.single.permissionMode, 'bypass_permissions');
      expect(run.kernel.permission.options.map((o) => o.id), ['default']);
      expect(run.kernel.permission.selected, 'default');
    });

    test(
      'shows pending full access only for the edition that remembered it',
      () async {
        for (final (model, stored, pending) in [
          (globalRef, <String, String>{}, false),
          (globalRef, {'qoder-cn-acp': 'bypass_permissions'}, false),
          (ref, {'qoder-acp': 'bypass_permissions'}, false),
          (ref, {'qoder-cn-acp': 'bypass_permissions'}, true),
        ]) {
          final run = start(
            providers,
            {'model': model},
            permissionPreferences: _mapPermissionPreferences(stored),
            createCli: _PermissionCli.new,
          );
          addTearDown(run.kernel.dispose);
          final reason = '$model $stored';
          expect(run.kernel.permission.options.map((o) => o.id), [
            pending ? 'qoderFullAccessPending' : 'default',
          ], reason: reason);
          expect(
            run.kernel.permission.selected,
            pending ? 'qoderFullAccessPending' : 'default',
            reason: reason,
          );
          run.kernel.prepare();
          await pumpEventQueue();
          expect(
            run.launches.single.permissionMode,
            pending ? 'bypass_permissions' : 'default',
            reason: reason,
          );
          expect(
            run.kernel.permission.selected,
            pending ? 'bypassPermissions' : 'default',
            reason: reason,
          );
        }
      },
    );

    test('does not offer either local agent in an SSH project', () {
      final (:kernel, :launches, clis: _, environments: _) = start(
        providers,
        {},
        cwd: 'ssh://test-host/p',
      );
      addTearDown(kernel.dispose);
      expect(
        kernel.model.options.map((option) => option.id),
        isNot(contains(anyOf(ref, globalRef))),
      );
      expect(launches, isEmpty);
    });
  });

  group('Grok Build ACP', () {
    const ref = '@grok/grok-4';
    const fastRef = '@grok/grok-4-fast';
    setUp(() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await providers.save(_grok);
    });

    test('uses the local Grok CLI with default approvals, no HTTP environment '
        'and raw efforts', () async {
      final (:kernel, :launches, :environments, :clis) = start(providers, {
        'model': ref,
        'mode': 'plan',
        'permission': 'bypassPermissions',
        'effort': 'high',
      });
      addTearDown(kernel.dispose);
      expect(kernel.model.options.map((option) => option.id), contains(ref));
      expect(kernel.mode.options.map((option) => option.id), ['agent']);
      expect(kernel.mode.selected, 'agent');
      expect(kernel.permission.options.map((option) => option.id), [
        'default',
        'bypassPermissions',
      ]);
      expect(
        kernel.permission.options
            .singleWhere((option) => option.id == 'bypassPermissions')
            .caution,
        isTrue,
      );
      expect(kernel.permission.selected, 'default');
      expect(kernel.permissionScope, (
        id: GrokEdition.kernelId,
        label: GrokEdition.label,
      ));
      expect(kernel.contextSize.optionsFor(ref), isEmpty);

      // Pickable before the CLI is prepared; invalid choices change nothing.
      kernel.permission.select('bypassPermissions');
      expect(kernel.permission.selected, 'bypassPermissions');
      kernel.permission.select('acceptEdits');
      expect(kernel.permission.selected, 'bypassPermissions');
      kernel.permission.select('default');
      expect(kernel.permission.selected, 'default');

      kernel.prepare();
      await pumpEventQueue();
      final launch = launches.single;
      expect(launch.grok, isTrue);
      expect(launch.qoder, isNull);
      expect(launch.agy, isFalse);
      expect(launch.model, 'grok-4');
      expect(launch.effort, 'high');
      expect(launch.thinking, isNull);
      expect(launch.permissionMode, 'default');
      expect(launch.env, isNull);
      expect(environments, isEmpty);
      expect(clis.single.requests('set_permission_mode'), isEmpty);

      kernel.mode.select('plan');
      kernel.permission.select('bypassPermissions');
      await pumpEventQueue();
      expect(kernel.mode.selected, 'agent');
      expect(kernel.permission.selected, 'bypassPermissions');
      expect(launch.permissionMode, 'default');
      expect(clis.single.requests('set_permission_mode'), isEmpty);

      kernel.model.select(fastRef);
      await pumpEventQueue();
      expect(clis.single.requests('set_model').single['model'], 'grok-4-fast');
      expect(clis.single.requests('apply_flag_settings').single['settings'], {
        'effortLevel': 'high',
        'alwaysThinkingEnabled': true,
      });

      (kernel as SelectsEffort).effort.select(fastRef, 'low');
      await pumpEventQueue();
      expect(clis.single.requests('apply_flag_settings').last['settings'], {
        'effortLevel': 'low',
        'alwaysThinkingEnabled': true,
      });
    });

    test('answers GrokTool locally in full access and asks again after '
        'revoking', () async {
      final stored = <String, String>{};
      final (:kernel, :launches, :clis, environments: _) = start(providers, {
        'model': ref,
        'permission': 'bypassPermissions',
      }, permissionPreferences: _mapPermissionPreferences(stored));
      addTearDown(kernel.dispose);
      final interactions = <InteractionRequest>[];
      final resolved = <String>[];
      kernel.events.listen((event) {
        if (event case InteractionRequested(:final request)) {
          interactions.add(request);
        } else if (event case InteractionResolved(:final requestId)) {
          resolved.add(requestId);
        }
      });
      kernel.prepare();
      await pumpEventQueue();
      final launch = launches.single;
      final cli = clis.single;
      expect(launch.grok, isTrue);
      expect(launch.permissionMode, 'default');
      expect(kernel.permission.selected, 'default');

      void ask(String id, Map<String, Object?> input) =>
          cli.push(_grokToolRequest(id, input));

      // Claude Code's own bypass picked in settings does not approve Grok.
      ask('g1', {'path': 'a.txt'});
      await pumpEventQueue();
      expect(interactions, hasLength(1));
      expect((interactions.single as ApprovalRequest).toolName, 'GrokTool');
      expect(cli.responses, isEmpty);
      kernel.answer('g1', const ApprovalAnswer(ApprovalDecision.deny));
      await pumpEventQueue();
      expect(cli.responses.single['behavior'], 'deny');
      expect(resolved, ['g1']);

      kernel.permission.select('bypassPermissions');
      expect(stored[GrokEdition.kernelId], 'bypassPermissions');
      ask('g2', {'command': 'make'});
      await pumpEventQueue();
      expect(interactions, hasLength(1));
      expect(cli.responses, hasLength(2));
      expect(cli.responses.last, {
        'behavior': 'allow',
        'updatedInput': {'command': 'make'},
      });
      expect(resolved, ['g1']);
      expect(launch.permissionMode, 'default');
      expect(cli.requests('set_permission_mode'), isEmpty);

      kernel.permission.select('default');
      expect(stored[GrokEdition.kernelId], 'default');
      ask('g3', {'path': 'b.txt'});
      await pumpEventQueue();
      expect(interactions, hasLength(2));
      expect((interactions.last as ApprovalRequest).id, 'g3');
      expect(cli.responses, hasLength(2));

      // Picking full access with a card up leaves it for the user.
      kernel.permission.select('bypassPermissions');
      await pumpEventQueue();
      expect(resolved, ['g1']);
      expect(cli.responses, hasLength(2));
      ask('g4', {'path': 'c.txt'});
      await pumpEventQueue();
      expect(interactions, hasLength(2));
      expect(cli.responses, hasLength(3));
      expect(cli.responses.last, {
        'behavior': 'allow',
        'updatedInput': {'path': 'c.txt'},
      });

      kernel.answer('g3', const ApprovalAnswer(ApprovalDecision.allowOnce));
      await pumpEventQueue();
      expect(cli.responses, hasLength(4));
      expect(cli.responses.last['behavior'], 'allow');
      expect((cli.responses.last['updatedInput'] as Map)['path'], 'b.txt');
      expect(resolved, containsAll(['g1', 'g3']));
      expect(launch.permissionMode, 'default');
      expect(cli.requests('set_permission_mode'), isEmpty);
    });

    test('keeps Grok full access per open session and remembers it', () async {
      final stored = <String, String>{};
      final preferences = _mapPermissionPreferences(stored);
      final first = start(providers, {
        'model': ref,
      }, permissionPreferences: preferences);
      final second = start(providers, {
        'model': ref,
      }, permissionPreferences: preferences);
      addTearDown(first.kernel.dispose);
      addTearDown(second.kernel.dispose);
      expect(first.kernel.permission.selected, 'default');
      expect(second.kernel.permission.selected, 'default');

      first.kernel.permission.select('bypassPermissions');
      expect(first.kernel.permission.selected, 'bypassPermissions');
      expect(stored, {GrokEdition.kernelId: 'bypassPermissions'});
      // The other already-open session is not elevated silently.
      expect(second.kernel.permission.selected, 'default');

      second.kernel.prepare();
      await pumpEventQueue();
      final cli = second.clis.single;
      final interactions = <InteractionRequest>[];
      second.kernel.events.listen((event) {
        if (event case InteractionRequested(:final request)) {
          interactions.add(request);
        }
      });
      cli.push(_grokToolRequest('g-other', {'path': 'b.txt'}));
      await pumpEventQueue();
      expect(interactions, hasLength(1));
      expect(cli.responses, isEmpty);

      final third = start(providers, {
        'model': ref,
      }, permissionPreferences: preferences);
      addTearDown(third.kernel.dispose);
      expect(third.kernel.permission.selected, 'bypassPermissions');

      first.kernel.permission.select('default');
      expect(stored, {GrokEdition.kernelId: 'default'});
      final fourth = start(providers, {
        'model': ref,
      }, permissionPreferences: preferences);
      addTearDown(fourth.kernel.dispose);
      expect(fourth.kernel.permission.selected, 'default');
    });

    test(
      'Grok full access does not leak to another kernel or its requests',
      () async {
        final stored = <String, String>{
          GrokEdition.kernelId: 'bypassPermissions',
        };
        final (:kernel, :launches, :clis, environments: _) = start(providers, {
          'model': ref,
        }, permissionPreferences: _mapPermissionPreferences(stored));
        addTearDown(kernel.dispose);
        expect(kernel.permission.selected, 'bypassPermissions');
        expect(kernel.permissionScope, (
          id: GrokEdition.kernelId,
          label: GrokEdition.label,
        ));
        kernel.model.select('@gw/gpt-5');
        expect(kernel.permissionScope, isNull);
        expect(kernel.permission.selected, 'default');

        final interactions = <InteractionRequest>[];
        kernel.events.listen((event) {
          if (event case InteractionRequested(:final request)) {
            interactions.add(request);
          }
        });
        kernel.send(const KernelTurn(id: 'c1', text: 'hello claude'));
        await pumpEventQueue();
        expect(launches.single.grok, isFalse);
        final cli = clis.single
          ..push({
            'type': 'system',
            'subtype': 'init',
            'session_id': 's-claude',
            'model': 'gpt-5',
          })
          ..push(_grokToolRequest('c-tool', {'command': 'make'}));
        await pumpEventQueue();
        expect(interactions, hasLength(1));
        expect(cli.responses, isEmpty);
        expect(stored[GrokEdition.kernelId], 'bypassPermissions');
      },
    );

    test(
      'reads a revoked Grok preference only when first switching to Grok',
      () async {
        final stored = <String, String>{
          GrokEdition.kernelId: 'bypassPermissions',
        };
        final (:kernel, :launches, :clis, environments: _) = start(providers, {
          'model': '@gw/gpt-5',
        }, permissionPreferences: _mapPermissionPreferences(stored));
        addTearDown(kernel.dispose);
        expect(kernel.permissionScope, isNull);
        // Another session revokes full access while this one is on Claude.
        stored[GrokEdition.kernelId] = 'default';

        kernel.model.select(ref);
        expect(kernel.permissionScope, (
          id: GrokEdition.kernelId,
          label: GrokEdition.label,
        ));
        expect(kernel.permission.selected, 'default');
        final interactions = <InteractionRequest>[];
        kernel.events.listen((event) {
          if (event case InteractionRequested(:final request)) {
            interactions.add(request);
          }
        });
        kernel.prepare();
        await pumpEventQueue();
        expect(launches.single.grok, isTrue);
        final cli = clis.single
          ..push(_grokToolRequest('g-lazy', {'path': 'a.txt'}));
        await pumpEventQueue();
        expect(interactions, hasLength(1));
        expect(cli.responses, isEmpty);
      },
    );

    test('remembers Grok full access for new and resumed chats without '
        'touching other kernels', () async {
      final launches = <ClaudeLaunch>[];
      final catalog = _KeptSession('kept-grok', 'Grok history');
      late final KernelDescriptor descriptor;
      descriptor = KernelDescriptor(
        id: MockKernels.claudeCode.id,
        label: MockKernels.claudeCode.label,
        icon: MockKernels.claudeCode.icon,
        description: '',
        catalog: catalog,
        create: (context) => ClaudeCodeKernel(
          descriptor,
          context,
          providers: providers,
          start: (launch) async {
            launches.add(launch);
            return FakeCli();
          },
        ),
      );
      final preferences = MemoryPreferenceStore({
        'settings': {'model': ref, 'permission': 'acceptEdits'},
        'agents': {
          catalog.session.id: {'model': ref, 'permission': 'default'},
        },
      });
      Future<Workspace> open() async {
        final workspace = Workspace(
          kernels: [descriptor],
          preferences: preferences,
        );
        addTearDown(workspace.dispose);
        await workspace.load();
        return workspace;
      }

      final first = await open();
      final existing = first.threadOfSession(catalog.session.id)!.session;
      existing.attach();
      await pumpEventQueue();
      expect(launches.last.grok, isTrue);
      expect(launches.last.permissionMode, 'default');
      expect(existing.permissionScope, (
        id: GrokEdition.kernelId,
        label: GrokEdition.label,
      ));
      expect(existing.permissions!.selected.id, 'default');
      expect(existing.permissions!.options.map((option) => option.id), [
        'default',
        'bypassPermissions',
      ]);
      final options = existing.permissions!;
      options.onSelected(
        options.options.singleWhere((o) => o.id == 'bypassPermissions'),
      );
      expect(existing.permissions!.selected.id, 'bypassPermissions');
      await pumpEventQueue();
      final settings = preferences.preferences['settings'] as Map;
      expect(settings['grok-acp.permission'], 'bypassPermissions');
      expect(settings['permission'], 'acceptEdits');

      final reopened = await open();
      final resumed = reopened.threadOfSession(catalog.session.id)!.session;
      resumed.attach();
      await pumpEventQueue();
      expect(launches.last.resume, catalog.session.id);
      expect(launches.last.permissionMode, 'default');
      expect(resumed.permissions!.selected.id, 'bypassPermissions');

      final fresh = reopened.create().session;
      fresh.attach();
      await pumpEventQueue();
      expect(launches.last.permissionMode, 'default');
      expect(fresh.permissions!.selected.id, 'bypassPermissions');

      final resumedOptions = resumed.permissions!;
      resumedOptions.onSelected(
        resumedOptions.options.singleWhere((o) => o.id == 'default'),
      );
      await pumpEventQueue();
      expect(resumed.permissions!.selected.id, 'default');
      expect(fresh.permissions!.selected.id, 'bypassPermissions');
      final afterRevoke = (await open()).create().session;
      afterRevoke.attach();
      await pumpEventQueue();
      expect(afterRevoke.permissions!.selected.id, 'default');
    });

    test('delivers model and effort settings before a queued prompt', () async {
      final deferred = <_DeferredSettingsCli>[];
      final (:kernel, :launches, :environments, clis: _) = start(
        providers,
        {'model': ref, 'effort': 'high'},
        createCli: (_) {
          final cli = _DeferredSettingsCli();
          deferred.add(cli);
          return cli;
        },
      );
      addTearDown(kernel.dispose);
      kernel.prepare();
      await pumpEventQueue();
      final cli = deferred.single;
      expect(launches.single.grok, isTrue);

      kernel.model.select(fastRef);
      await pumpEventQueue();
      expect(cli.heldSubtype, 'set_model');
      kernel.send(const KernelTurn(id: 'g1', text: 'first grok turn'));
      await pumpEventQueue();
      expect(cli.users, isEmpty);
      cli.releaseNext();
      await pumpEventQueue();
      expect(cli.heldSubtype, 'apply_flag_settings');
      expect(cli.users, isEmpty);
      cli.releaseNext();
      await pumpEventQueue();
      expect(cli.users, hasLength(1));
      expect(cli.requests('set_model').single['model'], 'grok-4-fast');
      expect(cli.requests('apply_flag_settings').last['settings'], {
        'effortLevel': 'high',
        'alwaysThinkingEnabled': true,
      });

      cli
        ..push({
          'type': 'system',
          'subtype': 'init',
          'session_id': 's-grok',
          'model': 'grok-4-fast',
          'permissionMode': 'default',
        })
        ..push({
          'type': 'assistant',
          'message': {
            'id': 'm1',
            'role': 'assistant',
            'model': 'grok-4-fast',
            'content': [
              {'type': 'text', 'text': 'ok'},
            ],
          },
        })
        ..push({'type': 'result', 'subtype': 'success', 'is_error': false});
      await pumpEventQueue();

      (kernel as SelectsEffort).effort.select(fastRef, 'low');
      await pumpEventQueue();
      expect(cli.heldSubtype, 'apply_flag_settings');
      kernel.send(const KernelTurn(id: 'g2', text: 'second grok turn'));
      await pumpEventQueue();
      expect(cli.users, hasLength(1));
      cli.releaseNext();
      await pumpEventQueue();
      expect(cli.users, hasLength(2));
      expect(cli.requests('apply_flag_settings').last['settings'], {
        'effortLevel': 'low',
        'alwaysThinkingEnabled': true,
      });
      final settingIndex = cli.written.indexWhere(
        (m) =>
            m['type'] == 'control_request' &&
            (m['request'] as Map)['subtype'] == 'apply_flag_settings',
      );
      final userIndex = cli.written.indexWhere((m) => m['type'] == 'user');
      expect(settingIndex, lessThan(userIndex));
    });

    test('marks turns with the grok-acp kernel across switches', () async {
      final switches = <KernelSwitchItem>[];
      final (:kernel, :launches, :clis, environments: _) = start(providers, {
        'model': ref,
      });
      addTearDown(kernel.dispose);
      kernel.events.listen((event) {
        if (event is ItemUpserted && event.item is KernelSwitchItem) {
          switches.add(event.item as KernelSwitchItem);
        }
      });

      kernel.send(const KernelTurn(id: 'g1', text: 'hello grok'));
      await pumpEventQueue();
      expect(launches.single.grok, isTrue);
      clis.single
        ..push({
          'type': 'system',
          'subtype': 'init',
          'session_id': 's-grok',
          'model': 'grok-4',
          'permissionMode': 'default',
        })
        ..push({
          'type': 'assistant',
          'message': {
            'id': 'm1',
            'role': 'assistant',
            'model': 'grok-4',
            'content': [
              {'type': 'text', 'text': 'hi'},
            ],
          },
        })
        ..push({'type': 'result', 'subtype': 'success', 'is_error': false});
      await pumpEventQueue();
      expect(switches, isEmpty);

      kernel.model.select('@gw/gpt-5');
      kernel.send(const KernelTurn(id: 'g2', text: 'back to claude'));
      await pumpEventQueue();
      expect(launches, hasLength(2));
      expect(launches.last.grok, isFalse);
      expect(switches.single.fromKernel, GrokEdition.kernelId);
      expect(switches.single.toKernel, 'claude-code');
      clis.last
        ..push({
          'type': 'system',
          'subtype': 'init',
          'session_id': 's-claude',
          'model': 'gpt-5',
        })
        ..push({'type': 'result', 'subtype': 'success', 'is_error': false});
      await pumpEventQueue();

      kernel.model.select(ref);
      kernel.send(const KernelTurn(id: 'g3', text: 'back to grok'));
      await pumpEventQueue();
      expect(launches, hasLength(3));
      expect(launches.last.grok, isTrue);
      expect(switches, hasLength(2));
      expect(switches.last.fromKernel, 'claude-code');
      expect(switches.last.toKernel, GrokEdition.kernelId);
    });

    test('is hidden and never launched in SSH or tool-configured '
        'workspaces', () async {
      final (:kernel, :launches, clis: _, environments: _) = start(providers, {
        'model': ref,
      }, cwd: 'ssh://test-host/p');
      addTearDown(kernel.dispose);
      expect(
        kernel.model.options.map((option) => option.id),
        isNot(contains(ref)),
      );
      kernel.prepare();
      await pumpEventQueue();
      expect(launches.single.grok, isFalse);

      for (final workspace in const [
        KernelWorkspace(folders: [], approvesAll: true),
        KernelWorkspace(folders: [], tools: []),
      ]) {
        final guardLaunches = <ClaudeLaunch>[];
        final guard = ClaudeCodeKernel(
          MockKernels.claudeCode,
          KernelContext(
            cwd: '/p',
            settings: const {'model': ref},
            workspace: () => workspace,
          ),
          start: (launch) async {
            guardLaunches.add(launch);
            return FakeCli();
          },
          providers: providers,
          providerEnvironment: (provider, model) async => {
            'ANTHROPIC_BASE_URL': 'http://127.0.0.1:12345/p/${provider.id}',
          },
        );
        addTearDown(guard.dispose);
        expect(
          guard.model.options.map((option) => option.id),
          isNot(contains(ref)),
        );
        guard.prepare();
        await pumpEventQueue();
        expect(guardLaunches.single.grok, isFalse);
      }
    });

    test('records a Grok turn\'s reported tokens, actual USD and model, not '
        'streamed zeros', () async {
      final ledger = UsageLedger(MemoryUsageStorage());
      final previous = UsageLedger.current;
      UsageLedger.current = ledger;
      addTearDown(() {
        UsageLedger.current = previous;
        ledger.dispose();
      });
      final (:kernel, :launches, :environments, :clis) = start(providers, {
        'model': ref,
        'effort': 'high',
      });
      addTearDown(kernel.dispose);
      final events = <KernelEvent>[];
      kernel.events.listen(events.add);
      kernel.send(const KernelTurn(id: 'g-usage', text: 'hello'));
      await pumpEventQueue();
      final cli = clis.single;
      cli.push({
        'type': 'system',
        'subtype': 'init',
        'session_id': 'grok-usage-session',
        'model': 'grok-4',
        'permissionMode': 'default',
      });
      await pumpEventQueue();
      // A streamed assistant usage figure must not replace the result's.
      cli.push({
        'type': 'assistant',
        'parent_tool_use_id': null,
        'message': {
          'id': 'm-usage',
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': 'hi'},
          ],
          'usage': {'input_tokens': 999, 'output_tokens': 1},
        },
      });
      cli.push({
        'type': 'result',
        'subtype': 'success',
        'is_error': false,
        'result': 'hi',
        'duration_ms': 1200,
        'stop_reason': 'end_turn',
        'model': 'grok-4.7-build-fast',
        'usage': {
          'input_tokens': 696,
          'output_tokens': 19,
          'cache_read_input_tokens': 18304,
          'cache_creation_input_tokens': 0,
          'reasoning_tokens': 18,
        },
        'grokCostUsd': 0.00724744,
      });
      await pumpEventQueue();

      final ended = events.whereType<TurnEnded>().single;
      expect(ended.usage?.inputTokens, 19000);
      expect(ended.usage?.outputTokens, 19);
      expect(ended.usage?.costUsd, closeTo(0.00724744, 1e-15));
      expect(ended.usage?.qoderCredits, isNull);

      final calls = await ledger.ofSession('grok-usage-session');
      expect(calls, hasLength(1));
      final call = calls.single;
      expect(call.provider, 'grok');
      expect(call.providerName, 'Grok Build');
      expect(call.protocol, 'grok');
      expect(call.model, 'grok-4.7-build-fast');
      expect(call.effort, 'high');
      expect(call.session, 'grok-usage-session');
      expect(
        (call.input, call.output, call.cacheRead, call.cacheWrite),
        (696, 19, 18304, 0),
      );
      expect(call.reasoning, 18);
      expect(call.reportedUsd, closeTo(0.00724744, 1e-15));
      expect(call.qoderCredits, isNull);
      expect(call.stopReason, 'end_turn');
      expect(call.failed, isFalse);
      expect(environments, isEmpty);
      expect(launches.single.grok, isTrue);
    });

    test('finishes a Grok turn at the meter\'s measured speed, not the '
        'stream\'s estimate', () async {
      final ledger = UsageLedger(MemoryUsageStorage());
      final previous = UsageLedger.current;
      UsageLedger.current = ledger;
      addTearDown(() {
        UsageLedger.current = previous;
        ledger.dispose();
      });
      final (:kernel, :clis, launches: _, environments: _) = start(providers, {
        'model': ref,
      });
      addTearDown(kernel.dispose);
      final events = <KernelEvent>[];
      kernel.events.listen(events.add);
      kernel.send(const KernelTurn(id: 'g-speed', text: 'hello'));
      await pumpEventQueue();
      final cli = clis.single;
      cli.push({
        'type': 'system',
        'subtype': 'init',
        'session_id': 'grok-speed-session',
        'model': 'grok-4',
        'permissionMode': 'default',
      });
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 120));
      cli.push({
        'type': 'stream_event',
        'parent_tool_use_id': null,
        'event': {
          'type': 'message_start',
          'message': {'id': 'm-speed', 'role': 'assistant', 'model': 'grok-4'},
        },
      });
      cli.push({
        'type': 'stream_event',
        'parent_tool_use_id': null,
        'event': {
          'type': 'content_block_start',
          'index': 0,
          'content_block': {'type': 'text', 'text': ''},
        },
      });
      cli.push({
        'type': 'stream_event',
        'parent_tool_use_id': null,
        'event': {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'text_delta', 'text': 'hello'},
        },
      });
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 350));
      cli.push({
        'type': 'stream_event',
        'parent_tool_use_id': null,
        'event': {
          'type': 'message_delta',
          'delta': {'stop_reason': 'end_turn'},
          'usage': {'output_tokens': 4},
        },
      });
      cli.push({
        'type': 'stream_event',
        'parent_tool_use_id': null,
        'event': {'type': 'message_stop'},
      });
      cli.push({
        'type': 'result',
        'subtype': 'success',
        'is_error': false,
        'result': 'hello',
        'duration_ms': 500,
        'stop_reason': 'end_turn',
        'model': 'grok-4',
        'usage': {
          'input_tokens': 100,
          'output_tokens': 4,
          'cache_read_input_tokens': 0,
          'cache_creation_input_tokens': 0,
        },
        'grokCostUsd': 0.01,
      });
      await pumpEventQueue();

      final ended = events.whereType<TurnEnded>().single;
      final call = (await ledger.ofSession('grok-speed-session')).single;
      expect(call.firstToken, isNotNull);
      expect(call.speed, isNotNull);
      expect(call.reportedUsd, closeTo(0.01, 1e-15));
      expect(ended.usage?.outputTokens, 4);
      expect(ended.usage?.costUsd, closeTo(0.01, 1e-15));
      // The stored line keeps whole milliseconds; still the same measure.
      expect(ended.usage?.tokensPerSecond, closeTo(call.speed!, 0.1));
    });

    test('keeps a restarted Grok process\'s first turn cost whole despite a '
        'lower process total', () async {
      final (:kernel, :launches, :clis, environments: _) = start(providers, {
        'model': ref,
      });
      addTearDown(kernel.dispose);
      final ends = <TurnEnded>[];
      final costs = <double?>[];
      kernel.events.listen((event) {
        if (event is TurnEnded) ends.add(event);
        if (event is StatsReported) costs.add(event.stats.costUsd);
      });

      kernel.send(const KernelTurn(id: 'g-cost-1', text: 'one'));
      await pumpEventQueue();
      clis[0]
        ..push({
          'type': 'system',
          'subtype': 'init',
          'session_id': 'grok-old-session',
          'model': 'grok-4',
          'permissionMode': 'default',
        })
        ..push({
          'type': 'result',
          'subtype': 'success',
          'is_error': false,
          'result': 'one',
          'duration_ms': 100,
          'stop_reason': 'end_turn',
          'model': 'grok-4',
          'grokCostUsd': 0.05,
          'total_cost_usd': 0.05,
        });
      await pumpEventQueue();
      expect(ends.last.usage?.costUsd, closeTo(0.05, 1e-15));
      expect(costs.last, closeTo(0.05, 1e-15));

      kernel.model.select('@gw/gpt-5');
      kernel.send(const KernelTurn(id: 'g-cost-away', text: 'away'));
      await pumpEventQueue();
      expect(launches, hasLength(2));
      clis[1]
        ..push({
          'type': 'system',
          'subtype': 'init',
          'session_id': 'claude-away-session',
          'model': 'gpt-5',
        })
        ..push({
          'type': 'result',
          'subtype': 'success',
          'is_error': false,
          'result': 'away',
          'duration_ms': 100,
        });
      await pumpEventQueue();
      expect(ends.last.usage?.costUsd, isNull);
      expect(costs.last, closeTo(0.05, 1e-15));

      kernel.model.select(ref);
      kernel.send(const KernelTurn(id: 'g-cost-2', text: 'two'));
      await pumpEventQueue();
      expect(launches, hasLength(3));
      clis[2]
        ..push({
          'type': 'system',
          'subtype': 'init',
          'session_id': 'grok-new-session',
          'model': 'grok-4',
          'permissionMode': 'default',
        })
        ..push({
          'type': 'result',
          'subtype': 'success',
          'is_error': false,
          'result': 'two',
          'duration_ms': 100,
          'stop_reason': 'end_turn',
          'model': 'grok-4',
          'grokCostUsd': 0.06,
          'total_cost_usd': 0.06,
        });
      await pumpEventQueue();
      expect(ends.last.usage?.costUsd, closeTo(0.06, 1e-15));
      expect(costs.last, closeTo(0.11, 1e-15));
    });

    test(
      'attributes each Grok turn cost to that turn\'s message time',
      () async {
        final ledger = _ExactUsageLedger();
        final previous = UsageLedger.current;
        UsageLedger.current = ledger;
        addTearDown(() {
          UsageLedger.current = previous;
          ledger.dispose();
        });
        final (:kernel, :clis, launches: _, environments: _) = start(
          providers,
          {'model': ref},
        );
        addTearDown(kernel.dispose);
        final transcript = Transcript();
        kernel.events.listen(transcript.apply);

        kernel.send(const KernelTurn(id: 'g-attr-1', text: 'first'));
        await pumpEventQueue();
        final cli = clis.single;
        cli
          ..push({
            'type': 'system',
            'subtype': 'init',
            'session_id': 'grok-attribution-session',
            'model': 'grok-4',
            'permissionMode': 'default',
          })
          ..push({
            'type': 'result',
            'subtype': 'success',
            'is_error': false,
            'result': 'first answer',
            'duration_ms': 1,
            'stop_reason': 'end_turn',
            'model': 'grok-4',
            'usage': {
              'input_tokens': 100,
              'output_tokens': 10,
              'cache_read_input_tokens': 0,
              'cache_creation_input_tokens': 0,
            },
            'grokCostUsd': 0.025,
          });
        await pumpEventQueue();
        await Future<void>.delayed(const Duration(milliseconds: 10));

        kernel.send(const KernelTurn(id: 'g-attr-2', text: 'second'));
        await pumpEventQueue();
        cli.push({
          'type': 'result',
          'subtype': 'success',
          'is_error': false,
          'result': 'second answer',
          'duration_ms': 1,
          'stop_reason': 'end_turn',
          'model': 'grok-4',
          'usage': {
            'input_tokens': 200,
            'output_tokens': 20,
            'cache_read_input_tokens': 0,
            'cache_creation_input_tokens': 0,
          },
          'grokCostUsd': 0.007,
        });
        await pumpEventQueue();

        final first = transcript.itemAt(
          transcript.indexOf('g-attr-1')!,
        ) as UserMessageItem;
        final second = transcript.itemAt(
          transcript.indexOf('g-attr-2')!,
        ) as UserMessageItem;
        expect(first.worked, const Duration(milliseconds: 1));
        expect(second.worked, const Duration(milliseconds: 1));
        final calls = await ledger.ofSession('grok-attribution-session');
        expect(calls, hasLength(2));
        expect(calls[1].at.isBefore(second.sentAt!), isFalse);
        final costs = turnCostsOf(calls, [
          (sentAt: first.sentAt, worked: first.worked),
          (sentAt: second.sentAt, worked: second.worked),
        ], prices: UsagePrices());
        expect(costs[0]!.byCurrency['USD'], closeTo(0.025, 1e-15));
        expect(costs[1]!.byCurrency['USD'], closeTo(0.007, 1e-15));
      },
    );

    test(
      'attributes reopened Grok turns from their stored message times',
      () async {
        final base = DateTime.utc(2026, 12, 18, 10);
        final ledger = UsageLedger(MemoryUsageStorage(), clock: () => base);
        final previous = UsageLedger.current;
        UsageLedger.current = ledger;
        addTearDown(() {
          UsageLedger.current = previous;
          ledger.dispose();
        });
        final (:kernel, :clis, launches: _, environments: _) = start(
          providers,
          {'model': ref},
        );
        addTearDown(kernel.dispose);

        final firstStored = base.add(
          const Duration(seconds: 1, milliseconds: 566, microseconds: 3),
        );
        final firstPromptAt = base.add(
          const Duration(seconds: 1, milliseconds: 566, microseconds: 400),
        );
        final secondStored = base.add(
          const Duration(seconds: 10, milliseconds: 100, microseconds: 2),
        );
        final secondPromptAt = base.add(
          const Duration(seconds: 10, milliseconds: 100, microseconds: 600),
        );

        kernel.send(const KernelTurn(id: 'g-reopen-1', text: 'first'));
        await pumpEventQueue();
        final cli = clis.single;
        cli
          ..push({
            'type': 'system',
            'subtype': 'init',
            'session_id': 'grok-reopen-session',
            'model': 'grok-4',
            'permissionMode': 'default',
          })
          ..push({
            'type': 'result',
            'subtype': 'success',
            'is_error': false,
            'result': 'first answer',
            'duration_ms': 5000,
            'stop_reason': 'end_turn',
            'model': 'grok-4',
            'prompt_at': firstPromptAt.toIso8601String(),
            'usage': {
              'input_tokens': 100,
              'output_tokens': 10,
              'cache_read_input_tokens': 0,
              'cache_creation_input_tokens': 0,
            },
            'grokCostUsd': 0.025,
          });
        await pumpEventQueue();
        await Future<void>.delayed(const Duration(milliseconds: 10));

        kernel.send(const KernelTurn(id: 'g-reopen-2', text: 'second'));
        await pumpEventQueue();
        cli.push({
          'type': 'result',
          'subtype': 'success',
          'is_error': false,
          'result': 'second answer',
          'duration_ms': 2000,
          'stop_reason': 'end_turn',
          'model': 'grok-4',
          'prompt_at': secondPromptAt.toIso8601String(),
          'usage': {
            'input_tokens': 200,
            'output_tokens': 20,
            'cache_read_input_tokens': 0,
            'cache_creation_input_tokens': 0,
          },
          'grokCostUsd': 0.007,
        });
        await pumpEventQueue();

        final calls = await ledger.ofSession('grok-reopen-session');
        expect(calls, hasLength(2));
        expect(calls[0].at.isBefore(firstStored), isTrue);
        expect(calls[1].at.isBefore(secondStored), isTrue);
        final costs = turnCostsOf(calls, [
          (sentAt: firstStored, worked: const Duration(milliseconds: 5000)),
          (sentAt: secondStored, worked: const Duration(milliseconds: 2000)),
        ], prices: UsagePrices());
        expect(costs[0]!.byCurrency['USD'], closeTo(0.025, 1e-15));
        expect(costs[1]!.byCurrency['USD'], closeTo(0.007, 1e-15));
      },
    );

    test(
      'reports Grok context usage to the conversation after a turn',
      () async {
        const context = {
          'totalTokens': 19026,
          'maxTokens': 256000,
          'rawMaxTokens': 256000,
          'percentage': 7,
          'categories': [
            {'name': 'Messages', 'tokens': 19026, 'kind': 'used'},
            {'name': 'Free space', 'tokens': 236974, 'kind': 'free'},
          ],
          'isAutoCompactEnabled': false,
        };
        final (:kernel, :launches, :clis, environments: _) = start(
          providers,
          {'model': ref},
          createCli: (_) => FakeCli(
            answers: {'get_context_usage': Map<String, Object?>.from(context)},
          ),
        );
        addTearDown(kernel.dispose);
        final usages = <ContextUsage>[];
        kernel.events.listen((event) {
          if (event is UsageReported) usages.add(event.usage);
        });
        kernel.send(const KernelTurn(id: 'g-context', text: 'hello'));
        await pumpEventQueue();
        final cli = clis.single;
        cli
          ..push({
            'type': 'system',
            'subtype': 'init',
            'session_id': 'grok-context-session',
            'model': 'grok-4',
            'permissionMode': 'default',
          })
          ..push({
            'type': 'result',
            'subtype': 'success',
            'is_error': false,
            'result': 'hello',
            'duration_ms': 900,
            'stop_reason': 'end_turn',
            'model': 'grok-4',
            'usage': {
              'input_tokens': 100,
              'output_tokens': 10,
              'cache_read_input_tokens': 0,
              'cache_creation_input_tokens': 0,
            },
          });
        await pumpEventQueue();

        expect(launches.single.grok, isTrue);
        expect(cli.requests('get_context_usage'), isNotEmpty);
        final last = usages.last;
        expect(last.window, 256000);
        expect(last.used, 19026);
        expect(
          [for (final s in last.segments) (s.label, s.tokens, s.kind)],
          [
            ('Messages', 19026, ContextKind.used),
            ('Free space', 236974, ContextKind.free),
          ],
        );
        expect(kernel.contextWindow, 256000);
      },
    );
  });

  test('a session on a provider\'s model starts on it, its effort after '
      'the model and compacting within its window', () async {
    await providers.save(
      const ModelProvider(
        id: 'ag',
        name: 'Antigravity',
        protocol: ProviderProtocol.antigravity,
        accounts: [ProviderAccount(id: 'test')],
        models: [ProviderModel(id: 'gemini')],
      ),
    );
    final (:kernel, :launches, clis: _, :environments) = start(providers, {
      'model': '@gw/gpt-5',
      'effort': 'high',
    });
    kernel.prepare();
    await pumpEventQueue();
    final launch = launches.single;
    expect(launch.model, 'gpt-5(high)');
    // The CLI takes 200K for a model it does not know: told its window.
    expect(launch.env, {
      'CLAUDE_CODE_MAX_CONTEXT_TOKENS': '400000',
      'ANTHROPIC_BASE_URL': 'http://127.0.0.1:12345/p/gw',
    });
    expect(launch.autocompact, 400000);
    // Through the proxy: not Claude Code's own effort.
    expect(launch.effort, isNull);
    expect(launch.thinking, isNull);
    expect(environments, [('gw', 'gpt-5(high)')]);
    expect(kernel.model.selected, '@gw/gpt-5');
    // Each name it may be switched to, known: else Claude Code asks the
    // model once (a request of its own) for each before it takes it.
    final picker = launch.settings['modelPicker'] as Map<String, Object?>;
    final options = [
      for (final row in picker['options']! as List<Object?>)
        (row! as Map<String, Object?>)['model'],
    ];
    expect(options, containsAll(['gpt-5', 'gpt-5(high)', 'plain(low)']));
    expect(options, isNot(contains('plain(medium)')));
    expect(options.where((model) => '$model'.startsWith('off')), isEmpty);
    // Let through an allowlist of the user's own settings, which would
    // swap them for one of Claude's (#219).
    expect(
      launch.settings['availableModels'],
      containsAll([...options, 'haiku', '@gw/gpt-5', '@gw/plain', '@other/m']),
    );
    expect(launch.allowlist, isNot(contains('@gw/off')));
    expect(launch.allowlist, isNot(contains('@ag/gemini')));
    expect(options, isNot(contains('@gw/gpt-5')));
    expect(options, isNot(contains('@gw/plain')));
    expect(options, isNot(contains('@other/m')));
    kernel.dispose();
  });

  test('the picker lists Claude Code\'s models, then each provider\'s, '
      'grouped', () async {
    final (:kernel, launches: _, clis: _, environments: _) = start(
      providers,
      const {},
    );
    kernel.prepare();
    await pumpEventQueue();
    final options = kernel.model.options;
    expect(options.map((o) => o.group?.id).toSet().toList(), [
      builtinProviderId,
      'gw',
      'other',
    ]);
    final gpt = options.firstWhere((o) => o.id == '@gw/gpt-5');
    expect(gpt.label, 'GPT-5');
    expect(gpt.description, 'gpt-5 · 400K');
    expect(gpt.group!.label, 'Gateway');
    expect(options.map((o) => o.id), isNot(contains('@gw/off')));

    // A provider that failed is marked on its heading.
    providers.reportError('gw', 'HTTP 401: bad key');
    expect(
      kernel.model.options
          .firstWhere((o) => o.id == '@gw/gpt-5')
          .group!
          .warning,
      'HTTP 401: bad key',
    );

    // Turned off, Claude Code's own are left out, in use or not.
    await providers.setBuiltinHidden(true);
    expect(
      kernel.model.options.map((o) => o.group?.id),
      isNot(contains(builtinProviderId)),
    );
    kernel.model.select('@gw/gpt-5');
    await pumpEventQueue();
    expect(
      kernel.model.options.map((o) => o.group?.id),
      isNot(contains(builtinProviderId)),
    );
    kernel.dispose();
  });

  test('on BaoCode\'s own core, the machine\'s Claude Code is not offered: '
      'a model of none (one of its own, picked on the CLI) is the first '
      'upstream\'s', () async {
    ClaudeCore.current = () => ClaudeCore.builtin;
    final (:kernel, :launches, clis: _, :environments) = start(providers, {
      'model': 'opus',
    });
    kernel.prepare();
    await pumpEventQueue();
    expect(kernel.model.options.map((o) => o.group?.id).toSet(), {
      'gw',
      'other',
    });
    expect(kernel.model.selected, '@gw/gpt-5');
    // Started on it, as on any upstream: its environment over the user's.
    expect(launches.single.env, isNotNull);
    expect(environments.single.$1, 'gw');
    kernel.model.select('@other/m');
    expect(kernel.model.selected, '@other/m');
    kernel.dispose();
  });

  test('on BaoCode\'s own core with no upstream, nothing is picked', () async {
    ClaudeCore.current = () => ClaudeCore.builtin;
    final (:kernel, launches: _, clis: _, environments: _) = start(
      ModelProviders.memory(),
      const {'model': 'opus'},
    );
    expect(kernel.model.options, isEmpty);
    expect(kernel.model.selected, isNull);
    kernel.dispose();
  });

  test('Claude Code with no models known yet (not logged in, or on a '
      'provider since the app started) still offers its "Default"; each '
      'heading and model has an icon', () async {
    final clis = <FakeCli>[];
    final kernel = ClaudeCodeKernel(
      MockKernels.claudeCode,
      const KernelContext(cwd: '/p'),
      start: (launch) async {
        final cli = FakeCli(
          answers: {
            'initialize': {'commands': const [], 'models': const []},
          },
        );
        clis.add(cli);
        return cli;
      },
      providers: providers,
      providerEnvironment: (provider, model) async => const {},
    );
    kernel.prepare();
    await pumpEventQueue();
    expect(kernel.model.options.first.id, 'default');
    expect(kernel.model.options.first.group!.iconBuilder, isNotNull);
    // On a provider's model, it stays: picking it is how its models come.
    kernel.model.select('@gw/gpt-5');
    await pumpEventQueue();
    final options = kernel.model.options;
    expect(options.first.id, 'default');
    expect(options.first.group!.id, builtinProviderId);
    for (final option in options) {
      expect(option.iconBuilder, isNotNull, reason: option.id);
      expect(option.group!.iconBuilder, isNotNull, reason: option.id);
    }
    kernel.dispose();
  });

  test('Claude Code\'s own models are kept as it lists them, and listed '
      'from there in a run whose sessions are all on a provider', () async {
    final folder = await Directory.systemTemp.createTemp('model_cache');
    final storage = GlobalStorage(
      '${folder.path}/storage.json',
      debounce: Duration.zero,
    );
    await storage.load();
    ClaudeCodeKernel.modelCache = storage;
    addTearDown(() async {
      ClaudeCodeKernel.modelCache = null;
      await folder.delete(recursive: true);
    });
    const opus = {'value': 'opus', 'displayName': 'Opus'};
    ClaudeCodeKernel kernelOn(String? model, List<Object?> listed) =>
        ClaudeCodeKernel(
          MockKernels.claudeCode,
          KernelContext(cwd: '/p', settings: {'model': ?model}),
          start: (launch) async => FakeCli(
            answers: {
              'initialize': {'commands': const [], 'models': listed},
            },
          ),
          providers: providers,
          providerEnvironment: (provider, model) async => const {},
        );

    // On its own: what it lists is kept.
    final own = kernelOn(null, [opus]);
    own.prepare();
    await pumpEventQueue();
    own.dispose();
    for (var i = 0; i < 100; i++) {
      if (storage.get<List<Object?>>(ClaudeCodeKernel.modelCacheKey) != null) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await storage.load();
    expect(storage.get<List<Object?>>(ClaudeCodeKernel.modelCacheKey), [opus]);

    // The next run, on a provider: its models listed from the cache, and
    // what the CLI lists on the provider not kept over them.
    ClaudeCodeKernel.modelCache = storage;
    final onProvider = kernelOn('@gw/gpt-5', [
      {'value': 'gpt-5'},
    ]);
    onProvider.prepare();
    await pumpEventQueue();
    final opusOption = onProvider.model.options.firstWhere(
      (o) => o.id == 'opus',
    );
    expect(opusOption.label, 'Opus');
    expect(opusOption.group!.id, builtinProviderId);
    expect(onProvider.model.options.map((o) => o.id), isNot(contains('gpt-5')));
    await storage.load();
    expect(storage.get<List<Object?>>(ClaudeCodeKernel.modelCacheKey), [opus]);
    onProvider.dispose();
  });

  for (final longOnly in [false, true]) {
    test('restores the selected Opus 5.5 context on project open '
        '(1M-only catalog: $longOnly)', () async {
      const opus = {'value': 'opus', 'displayName': 'Opus 5.5'};
      const opusLong = {
        'value': 'opus[1m]',
        'resolvedModel': 'claude-opus-5-5',
        'displayName': 'Opus 5.5 (1M context)',
      };
      const defaultModel = {'value': 'default', 'displayName': 'Default'};
      final catalog = [defaultModel, if (!longOnly) opus, opusLong];
      final folder = await Directory.systemTemp.createTemp('opus_context');
      final storage = GlobalStorage('${folder.path}/storage.json');
      await storage.load();
      await storage.set(ClaudeCodeKernel.modelCacheKey, catalog);
      ClaudeCodeKernel.modelCache = storage;
      addTearDown(() async {
        ClaudeCodeKernel.modelCache = null;
        await folder.delete(recursive: true);
      });

      final launches = <ClaudeLaunch>[];
      late FakeCli cli;
      final kernel = ClaudeCodeKernel(
        MockKernels.claudeCode,
        KernelContext(
          cwd: '/p',
          settings: {
            'model': 'opus',
            'context': '200k', // the overall default, not Opus's own choice
            modelSettingKey(KernelChoiceKind.context, 'opus'): '1m',
          },
        ),
        start: (launch) async {
          launches.add(launch);
          return cli = FakeCli(
            answers: {
              'initialize': {
                'models': [
                  ...catalog,
                  if (longOnly)
                    {
                      'value': 'opus',
                      'displayName': 'opus',
                      'description': 'Custom model',
                    },
                ],
              },
              'get_context_usage': {'maxTokens': 200000, 'totalTokens': 1000},
            },
          );
        },
        providers: providers,
      );
      addTearDown(kernel.dispose);

      expect(kernel.model.selected, 'opus');
      expect(kernel.contextSize.selected, '1m');
      expect(kernel.contextWindow, 1000000);
      kernel.prepare();
      await pumpEventQueue();

      expect(launches.single.autocompact, 1000000);
      expect(launches.single.model, longOnly ? 'opus[1m]' : 'opus');
      final opusOption = kernel.model.options.singleWhere(
        (o) => o.id == 'opus',
      );
      expect(opusOption.label, longOnly ? 'Opus 5.5 (1M context)' : 'Opus 5.5');
      expect(kernel.model.selected, 'opus');
      expect(kernel.contextSize.selected, '1m');
      // The meter still reflects what the CLI actually reports.
      expect(kernel.contextWindow, 200000);
      expect(cli.requests('get_context_usage'), hasLength(1));
      if (!longOnly) {
        expect(cli.requests('set_model').single['model'], 'opus[1m]');
        final requests = [
          for (final msg in cli.written)
            if (msg['type'] == 'control_request')
              (msg['request'] as Map)['subtype'],
        ];
        expect(
          requests.indexOf('set_model'),
          lessThan(requests.indexOf('get_context_usage')),
        );
      }
    });
  }

  test('uses the CLI-reported Opus context when none was picked', () async {
    final launches = <ClaudeLaunch>[];
    final kernel = ClaudeCodeKernel(
      MockKernels.claudeCode,
      const KernelContext(cwd: '/p', settings: {'model': 'opus'}),
      start: (launch) async {
        launches.add(launch);
        return FakeCli(
          answers: {
            'initialize': {
              'models': [
                {'value': 'opus', 'displayName': 'Opus 5.5'},
              ],
            },
            'get_context_usage': {'maxTokens': 1048576, 'totalTokens': 1000},
          },
        );
      },
      providers: providers,
    );
    addTearDown(kernel.dispose);
    kernel.prepare();
    await pumpEventQueue();
    expect(launches.single.autocompact, isNull);
    expect(kernel.contextSize.selected, '1m');
    expect(kernel.contextWindow, 1048576);
  });

  test('a provider\'s model offers every effort and context, unless it has '
      'its own; Medium and its default context are picked', () async {
    final (:kernel, :launches, clis: _, environments: _) = start(providers, {
      'model': '@gw/gpt-5',
    });
    kernel.prepare();
    await pumpEventQueue();
    final effort = (kernel as SelectsEffort).effort;
    final contextSize = (kernel as SelectsContextSize).contextSize;
    expect(effort.optionsFor('@gw/gpt-5').map((o) => o.label), [
      'Disable',
      'Low',
      'Medium',
      'High',
      'X-High',
      'Max',
    ]);
    expect(effort.optionsFor('@gw/plain').map((o) => o.id), ['low', 'high']);
    expect(contextSize.optionsFor('@gw/gpt-5').map((o) => o.label), [
      '200K',
      '256K',
      '300K',
      '400K',
      '500K',
      '800K',
      '1M',
    ]);
    // The default context among its own.
    expect(contextSize.optionsFor('@other/m').map((o) => o.label), [
      '200K',
      '256K',
      '300K',
      '400K',
      '500K',
      '800K',
      '1M',
    ]);
    expect(contextSize.optionsFor('@gw/plain').map((o) => o.label), ['128K']);
    expect(effort.selected, 'medium');
    expect(contextSize.selected, '400000');
    expect(launches.single.model, 'gpt-5(medium)');
    kernel.dispose();
  });

  test('a context picked on a provider\'s model is compacted at from the '
      'next message', () async {
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@gw/gpt-5',
    });
    kernel.prepare();
    await pumpEventQueue();
    expect(launches.single.autocompact, 400000);
    final contextSize = (kernel as SelectsContextSize).contextSize;
    contextSize.select('@gw/gpt-5', '1000000');
    await pumpEventQueue();
    expect(contextSize.selected, '1000000');
    expect(launches, hasLength(1));
    kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
    await pumpEventQueue();
    expect(launches, hasLength(2));
    expect(launches.last.autocompact, 1000000);
    expect(launches.last.env?['CLAUDE_CODE_MAX_CONTEXT_TOKENS'], '1000000');
    kernel.dispose();
  });

  test(
    'a provider\'s own env has the last word on the model\'s window',
    () async {
      final launches = <ClaudeLaunch>[];
      final kernel = ClaudeCodeKernel(
        MockKernels.claudeCode,
        const KernelContext(cwd: '/p', settings: {'model': '@gw/gpt-5'}),
        start: (launch) async {
          launches.add(launch);
          return FakeCli();
        },
        providers: providers,
        providerEnvironment: (provider, model) async => {
          'CLAUDE_CODE_MAX_CONTEXT_TOKENS': '272000',
        },
      );
      kernel.prepare();
      await pumpEventQueue();
      expect(launches.single.env, {'CLAUDE_CODE_MAX_CONTEXT_TOKENS': '272000'});
      kernel.dispose();
    },
  );

  test('Disable turns thinking off: through the proxy, by the model\'s name; '
      'to an Anthropic upstream, as Claude Code\'s setting', () async {
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@other/m',
      'effort': 'none',
    });
    kernel.prepare();
    await pumpEventQueue();
    expect(launches.single.model, 'm');
    expect(launches.single.effort, isNull);
    expect(launches.single.thinking, isFalse);
    expect(launches.single.settings['alwaysThinkingEnabled'], isFalse);

    final effort = (kernel as SelectsEffort).effort;
    effort.select('@other/m', 'xhigh');
    await pumpEventQueue();
    expect(clis.single.requests('apply_flag_settings').last['settings'], {
      'effortLevel': 'xhigh',
      'alwaysThinkingEnabled': true,
    });
    effort.select('@other/m', 'none');
    await pumpEventQueue();
    expect(clis.single.requests('apply_flag_settings').last['settings'], {
      'alwaysThinkingEnabled': false,
    });
    kernel.dispose();

    final gateway = start(providers, {'model': '@gw/gpt-5', 'effort': 'none'});
    gateway.kernel.prepare();
    await pumpEventQueue();
    expect(gateway.launches.single.model, 'gpt-5(none)');
    expect(gateway.launches.single.thinking, isNull);
    gateway.kernel.dispose();
  });

  test('another model of the same provider is switched to in place', () async {
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@gw/gpt-5',
      'effort': 'low',
    });
    kernel.prepare();
    await pumpEventQueue();
    expect(kernel.switchRestarts('@gw/plain'), isFalse);
    kernel.model.select('@gw/plain');
    await pumpEventQueue();
    expect(launches, hasLength(1));
    // The effort goes after its name.
    expect(clis.single.requests('set_model').last['model'], 'plain(low)');
    expect(kernel.model.selected, '@gw/plain');

    kernel.model.select('@gw/gpt-5');
    await pumpEventQueue();
    (kernel as SelectsEffort).effort.select('@gw/gpt-5', 'high');
    await pumpEventQueue();
    expect(clis.single.requests('set_model').last['model'], 'gpt-5(high)');
    kernel.dispose();
  });

  test('a model the CLI refuses stays the one before only until the next '
      'message, which starts it again on the one picked', () async {
    final (:kernel, :launches, :clis, environments: _) = start(
      ModelProviders.memory(providers: [_twins]),
      {'model': '@tw/a'},
      refused: {'set_model'},
    );
    kernel.prepare();
    await pumpEventQueue();
    kernel.model.select('@tw/b');
    await pumpEventQueue();
    expect(clis.single.requests('set_model'), hasLength(1));
    expect(launches, hasLength(1));
    kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
    await pumpEventQueue();
    expect(launches, hasLength(2));
    expect(launches.last.model, startsWith('b'));
    expect(
      launches.last.settings['availableModels'],
      contains(launches.last.model),
    );
    kernel.dispose();
  });

  test('a model the CLI takes is not started again for', () async {
    final (:kernel, :launches, :clis, environments: _) = start(
      ModelProviders.memory(providers: [_twins]),
      {'model': '@tw/a'},
    );
    kernel.prepare();
    await pumpEventQueue();
    kernel.model.select('@tw/b');
    await pumpEventQueue();
    expect(clis.single.requests('set_model').single['model'], startsWith('b'));
    await pumpEventQueue();
    kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
    await pumpEventQueue();
    expect(launches, hasLength(1));
    kernel.dispose();
  });

  test('a provider\'s model is on its own context until one is picked '
      'for it, not on another model\'s (#914)', () async {
    final (:kernel, :launches, clis: _, environments: _) = start(providers, {
      'model': '@gw/gpt-5',
      // The last picked, with another model.
      'context': '200000',
    });
    kernel.prepare();
    await pumpEventQueue();
    final contextSize = (kernel as SelectsContextSize).contextSize;
    expect(contextSize.selected, '400000');
    expect(launches.single.autocompact, 400000);

    contextSize.select('@other/m', '1000000');
    await pumpEventQueue();
    expect(contextSize.selectedFor('@gw/gpt-5'), '400000');
    kernel.model.select('@gw/gpt-5');
    await pumpEventQueue();
    expect(contextSize.selected, '400000');
    kernel.dispose();
  });

  test('each model keeps its own effort and context: switched back to, it '
      'takes them up, not the ones before\'s', () async {
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@gw/gpt-5',
      // Kept from before: the other model's own.
      modelSettingKey(KernelChoiceKind.effort, '@other/m'): 'xhigh',
    });
    kernel.prepare();
    await pumpEventQueue();
    final effort = (kernel as SelectsEffort).effort;
    final contextSize = (kernel as SelectsContextSize).contextSize;
    effort.select('@gw/gpt-5', 'high');
    contextSize.select('@gw/gpt-5', '1000000');
    await pumpEventQueue();
    expect(effort.selectedFor('@other/m'), 'xhigh');

    // One never picked goes on with what there is.
    kernel.model.select('@gw/plain');
    await pumpEventQueue();
    expect(clis.single.requests('set_model').last['model'], 'plain(high)');
    effort.select('@gw/plain', 'low');
    await pumpEventQueue();
    expect(clis.single.requests('set_model').last['model'], 'plain(low)');
    // The menu shows each model's own.
    expect(effort.selectedFor('@gw/gpt-5'), 'high');
    expect(contextSize.selectedFor('@gw/gpt-5'), '1000000');
    expect(effort.selectedFor('@gw/plain'), 'low');

    kernel.model.select('@gw/gpt-5');
    await pumpEventQueue();
    expect(clis.single.requests('set_model').last['model'], 'gpt-5(high)');
    expect(effort.selected, 'high');
    expect(contextSize.selected, '1000000');
    expect(effort.selectedFor('@gw/plain'), 'low');
    expect(launches, hasLength(1));
    kernel.dispose();
  });

  test('Fast appears only on supported providers and stays with this chat '
      'and model', () async {
    await providers.save(_fastGateway);
    await providers.save(_codex);
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@fast/gpt-5',
      'effort': 'high',
    });
    kernel.prepare();
    await pumpEventQueue();
    final fast = (kernel as SelectsFast).fast;
    expect(fast.optionsFor('@fast/gpt-5').single.label, 'Fast');
    expect(fast.optionsFor('@codex/gpt-5'), hasLength(1));
    expect(fast.optionsFor('@gw/gpt-5'), isEmpty);
    expect(fast.optionsFor('@other/m'), isEmpty);
    expect(fast.optionsFor('default'), isEmpty);
    expect(fast.selected, 'standard');
    expect(launches.single.model, 'gpt-5(high)');
    final picker = launches.single.settings['modelPicker'] as Map;
    final options = [
      for (final row in picker['options']! as List) (row as Map)['model'],
    ];
    expect(options, containsAll(['gpt-5(high;fast)', 'gpt-5(;fast)']));

    fast.select('@fast/gpt-5', 'fast');
    await pumpEventQueue();
    expect(fast.selected, 'fast');
    expect(clis.single.requests('set_model').last['model'], 'gpt-5(high;fast)');
    (kernel as SelectsEffort).effort.select('@fast/gpt-5', 'low');
    await pumpEventQueue();
    expect(clis.single.requests('set_model').last['model'], 'gpt-5(low;fast)');

    kernel.model.select('@fast/gpt-5-mini');
    await pumpEventQueue();
    expect(fast.selected, 'standard');
    expect(clis.single.requests('set_model').last['model'], 'gpt-5-mini(low)');
    kernel.model.select('@fast/gpt-5');
    await pumpEventQueue();
    expect(fast.selected, 'fast');
    expect(clis.single.requests('set_model').last['model'], 'gpt-5(low;fast)');

    fast.select('@fast/gpt-5', 'fast');
    await pumpEventQueue();
    expect(fast.selected, 'standard');
    expect(clis.single.requests('set_model').last['model'], 'gpt-5(low)');
    kernel.dispose();

    final fresh = start(providers, {'model': '@fast/gpt-5', 'effort': 'low'});
    fresh.kernel.prepare();
    await pumpEventQueue();
    expect((fresh.kernel as SelectsFast).fast.selected, 'standard');
    expect(fresh.launches.single.model, 'gpt-5(low)');
    fresh.kernel.dispose();
  });

  test('Fast restores for this chat and its model only', () async {
    await providers.save(_fastGateway);
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@fast/gpt-5',
      'effort': 'high',
      'fast': 'fast',
      modelSettingKey(KernelChoiceKind.fast, '@fast/gpt-5'): 'fast',
      modelSettingKey(KernelChoiceKind.fast, '@fast/gpt-5-mini'): 'standard',
    });
    kernel.prepare();
    await pumpEventQueue();
    expect(launches.single.model, 'gpt-5(high;fast)');
    final fast = (kernel as SelectsFast).fast;
    expect(fast.selectedFor('@fast/gpt-5-mini'), 'standard');
    kernel.model.select('@fast/gpt-5-mini');
    await pumpEventQueue();
    expect(fast.selected, 'standard');
    kernel.dispose();
  });

  test(
    'another provider, before anything was said, starts again on it',
    () async {
      final (:kernel, :launches, clis: _, environments: _) = start(providers, {
        'model': '@gw/gpt-5',
      });
      kernel.prepare();
      await pumpEventQueue();
      expect(kernel.switchRestarts('@other/m'), isFalse);
      kernel.model.select('@other/m');
      await pumpEventQueue();
      expect(launches, hasLength(2));
      expect(launches.last.model, 'm');
      expect(launches.last.env, {
        'CLAUDE_CODE_MAX_CONTEXT_TOKENS': '200000',
        'ANTHROPIC_BASE_URL': 'http://127.0.0.1:12345/p/other',
      });

      // Back to Claude Code as set up: nothing injected.
      kernel.model.select('default');
      await pumpEventQueue();
      expect(launches, hasLength(3));
      expect(launches.last.env, isNull);
      kernel.dispose();
    },
  );

  test('another provider mid-conversation is asked about, and resumes the '
      'conversation on it with the next message', () async {
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@gw/gpt-5',
    });
    kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
    await pumpEventQueue();
    clis.last
      ..push({
        'type': 'system',
        'subtype': 'init',
        'session_id': 's1',
        'model': 'gpt-5',
      })
      ..push({'type': 'result', 'subtype': 'success', 'is_error': false});
    await pumpEventQueue();

    expect(kernel.switchRestarts('@other/m'), isTrue);
    expect(kernel.switchRestarts('@gw/plain'), isFalse);
    kernel.model.select('@other/m');
    await pumpEventQueue();
    expect(launches, hasLength(1), reason: 'not until the next message');
    expect(kernel.model.selected, '@other/m');

    kernel.send(const KernelTurn(id: 'u2', text: 'go on'));
    await pumpEventQueue();
    expect(launches, hasLength(2));
    expect(launches.last.resume, 's1');
    expect(launches.last.model, 'm');
    expect(clis.last.users.single['uuid'], 'u2');
    kernel.dispose();
  });

  test('Claude Code\'s own model picked mid-conversation, the provider\'s '
      'model removed meanwhile, resumes on it with the next message, not on '
      'the CLI started on the provider (#164)', () async {
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@gw/gpt-5',
    });
    kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
    await pumpEventQueue();
    clis.last
      ..push({
        'type': 'system',
        'subtype': 'init',
        'session_id': 's1',
        'model': 'gpt-5',
      })
      ..push({'type': 'result', 'subtype': 'success', 'is_error': false});
    await pumpEventQueue();

    await providers.save(
      _gateway.copyWith(
        models: [
          for (final model in _gateway.models)
            if (model.id != 'gpt-5') model,
        ],
      ),
    );
    await pumpEventQueue();
    // Its CLI resolves "opus" to the provider's model: let go, not told it.
    expect(clis.first.closed, isTrue);
    kernel.model.select('opus');
    await pumpEventQueue();
    expect(clis.first.requests('set_model'), isEmpty);
    expect(kernel.model.selected, 'opus');

    kernel.send(const KernelTurn(id: 'u2', text: 'go on'));
    await pumpEventQueue();
    expect(launches, hasLength(2));
    expect(launches.last.resume, 's1');
    expect(launches.last.model, 'opus');
    expect(launches.last.env, isNull);
    expect(clis.last.users.single['uuid'], 'u2');
    kernel.dispose();
  });

  test('Claude Code\'s own model picked by its effort or context, on a CLI '
      'started on a provider, is not told that CLI: it resumes on Claude '
      'Code with the next message (#164)', () async {
    for (final pick in <void Function(ClaudeCodeKernel)>[
      (kernel) => (kernel as SelectsEffort).effort.select('opus', 'high'),
      (kernel) =>
          (kernel as SelectsContextSize).contextSize.select('opus', '1m'),
    ]) {
      final (:kernel, :launches, :clis, environments: _) = start(providers, {
        'model': '@gw/gpt-5',
      });
      kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
      await pumpEventQueue();
      clis.last
        ..push({'type': 'system', 'subtype': 'init', 'session_id': 's1'})
        ..push({'type': 'result', 'subtype': 'success', 'is_error': false});
      await pumpEventQueue();

      pick(kernel);
      await pumpEventQueue();
      // That CLI would take "opus" for the provider's model.
      expect(clis.first.requests('set_model'), isEmpty);
      expect(clis.first.requests('apply_flag_settings'), isEmpty);
      expect(kernel.model.selected, 'opus');

      kernel.send(const KernelTurn(id: 'u2', text: 'go on'));
      await pumpEventQueue();
      expect(clis.first.closed, isTrue);
      expect(launches, hasLength(2));
      expect(launches.last.resume, 's1');
      expect(launches.last.env, isNull);
      expect(clis.last.users.single['uuid'], 'u2');
      kernel.dispose();
    }
  });

  test('another provider is taken up with the next message while the CLI '
      'still says it is at work after its turn', () async {
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@gw/gpt-5',
    });
    kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
    await pumpEventQueue();
    final first = clis.last
      ..push({'type': 'system', 'subtype': 'init', 'session_id': 's1'})
      ..push({
        'type': 'system',
        'subtype': 'session_state_changed',
        'state': 'running',
      })
      ..push({'type': 'result', 'subtype': 'success', 'is_error': true});
    await pumpEventQueue();

    kernel.model.select('opus');
    await pumpEventQueue();
    kernel.send(const KernelTurn(id: 'u2', text: 'go on'));
    await pumpEventQueue();
    expect(first.closed, isTrue);
    expect(first.users.map((u) => u['uuid']), ['u1']);
    expect(launches, hasLength(2));
    expect(launches.last.resume, 's1');
    expect(launches.last.model, 'opus');
    expect(launches.last.env, isNull);
    expect(clis.last.users.single['uuid'], 'u2');
    kernel.dispose();
  });

  test('another provider picked while the CLI starts again (back in view) '
      'is taken up with the next message, not by the CLI starting', () async {
    final launches = <ClaudeLaunch>[];
    final clis = <FakeCli>[];
    final ready = <Completer<void>>[];
    final kernel = ClaudeCodeKernel(
      MockKernels.claudeCode,
      const KernelContext(cwd: '/p', settings: {'model': '@gw/gpt-5'}),
      start: (launch) async {
        launches.add(launch);
        final cli = FakeCli();
        clis.add(cli);
        final started = Completer<void>();
        ready.add(started);
        await started.future;
        return cli;
      },
      providers: providers,
      providerEnvironment: (provider, model) async => {
        'ANTHROPIC_BASE_URL': 'http://proxy/${provider.id}',
      },
    );
    kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
    await pumpEventQueue();
    ready.last.complete();
    await pumpEventQueue();
    clis.last
      ..push({'type': 'system', 'subtype': 'init', 'session_id': 's1'})
      ..push({'type': 'result', 'subtype': 'success', 'is_error': false});
    await pumpEventQueue();
    kernel.release();
    expect(clis.last.closed, isTrue);

    // Back in view: it starts again, on the provider still.
    kernel.prepare();
    await pumpEventQueue();
    expect(launches, hasLength(2));
    kernel.model.select('opus');
    kernel.send(const KernelTurn(id: 'u2', text: 'go on'));
    await pumpEventQueue();
    ready[1].complete();
    await pumpEventQueue();
    expect(launches, hasLength(3));
    ready[2].complete();
    await pumpEventQueue();
    expect(clis[1].users, isEmpty);
    expect(clis[1].closed, isTrue);
    expect(launches.last.resume, 's1');
    expect(launches.last.model, 'opus');
    expect(launches.last.env, isNull);
    expect(clis.last.users.single['uuid'], 'u2');
    kernel.dispose();
  });

  test('another provider is taken up with the next message even while a '
      'task works in the background, which ends with the CLI', () async {
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': 'default',
    });
    kernel.send(const KernelTurn(id: 'u1', text: 'start the server'));
    await pumpEventQueue();
    final first = clis.last
      ..push({'type': 'system', 'subtype': 'init', 'session_id': 's1'})
      ..push({
        'type': 'system',
        'subtype': 'task_started',
        'task_id': 'b1',
        'task_type': 'local_bash',
        'description': 'Run the server',
        'is_backgrounded': true,
      })
      // Claude Code's own: out of its plan's usage.
      ..push({'type': 'result', 'subtype': 'success', 'is_error': true});
    await pumpEventQueue();

    kernel.model.select('@other/m');
    await pumpEventQueue();
    kernel.send(const KernelTurn(id: 'u2', text: 'go on'));
    await pumpEventQueue();
    expect(first.closed, isTrue);
    expect(first.users.map((u) => u['uuid']), ['u1']);
    expect(launches, hasLength(2));
    expect(launches.last.resume, 's1');
    expect(launches.last.model, 'm');
    expect(clis.last.users.single['uuid'], 'u2');

    // The task went with the CLI before: nothing keeps this one at work.
    clis.last.push({'type': 'result', 'subtype': 'success', 'is_error': false});
    await pumpEventQueue();
    kernel.release();
    expect(clis.last.closed, isTrue);
    kernel.dispose();
  });

  test('another provider picked while a turn retries is taken up with the '
      'next message: the turn stops, the messages queued go along', () async {
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': 'default',
    });
    final ended = <String>[];
    kernel.events.listen((event) {
      if (event case TurnEnded(:final turnId, interrupted: true)) {
        ended.add(turnId);
      }
    });
    kernel.send(const KernelTurn(id: 'u1', text: 'fix it'));
    await pumpEventQueue();
    // Out of its usage, Claude Code retries for minutes: the turn runs.
    final first = clis.last
      ..push({'type': 'system', 'subtype': 'init', 'session_id': 's1'});
    await pumpEventQueue();
    kernel.send(const KernelTurn(id: 'u2', text: 'and this'));
    await pumpEventQueue();
    expect(first.users.map((u) => u['uuid']), ['u1', 'u2']);

    kernel.model.select('@other/m');
    await pumpEventQueue();
    kernel.send(const KernelTurn(id: 'u3', text: 'go on'));
    await pumpEventQueue();
    expect(ended, ['u1']);
    expect(first.closed, isTrue);
    expect(first.users.map((u) => u['uuid']), ['u1', 'u2']);
    expect(launches, hasLength(2));
    expect(launches.last.resume, 's1');
    expect(launches.last.model, 'm');
    expect(clis.last.users.map((u) => u['uuid']), ['u2', 'u3']);
    kernel.dispose();
  });

  test('a message sent mid-turn on the same provider waits for the turn, '
      'on the same process', () async {
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@other/m',
    });
    kernel.send(const KernelTurn(id: 'u1', text: 'fix it'));
    await pumpEventQueue();
    clis.last.push({'type': 'system', 'subtype': 'init', 'session_id': 's1'});
    await pumpEventQueue();
    kernel.send(const KernelTurn(id: 'u2', text: 'and this'));
    await pumpEventQueue();
    expect(launches, hasLength(1));
    expect(clis.single.closed, isFalse);
    expect(clis.single.users.map((u) => u['uuid']), ['u1', 'u2']);
    kernel.dispose();
  });

  test('full access in Plan approves on a provider\'s model, with no '
      'classifier to leave commands to', () async {
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@other/m',
      'permission': 'bypassPermissions',
      'mode': 'plan',
    });
    final transcript = Transcript();
    kernel.events.listen(transcript.apply);
    kernel.send(const KernelTurn(id: 'u1', text: 'go'));
    await pumpEventQueue();
    // No classifier on the provider's model: Plan's commands are not left
    // to one (the CLI refuses what it cannot check there).
    expect(launches.single.autoModeDuringPlan, isFalse);
    final cli = clis.single;
    void ask(String id, String tool, Map<String, Object?> input) => cli.push({
      'type': 'control_request',
      'request_id': id,
      'request': {'subtype': 'can_use_tool', 'tool_name': tool, 'input': input},
    });
    const command = {'command': r'for f in a b; do grep x "$f"; done'};

    ask('r1', 'Bash', command);
    await pumpEventQueue();
    expect(transcript.pendingInteraction, isNull);
    expect(cli.responses.last['behavior'], 'allow');
    expect(cli.responses.last['updatedInput'], command);
    // The plan is still the user's: put to them, not approved here.
    ask('r2', 'ExitPlanMode', {'plan': '1. Do it'});
    await pumpEventQueue();
    expect(transcript.pendingInteraction, isNull);
    expect(cli.responses.last['message'], ClaudeTranslator.planPresented);
    kernel.dispose();
  });

  test('a provider gone since falls back to Claude Code\'s own', () async {
    final (:kernel, :launches, clis: _, :environments) = start(providers, {
      'model': '@removed/x',
    });
    kernel.prepare();
    await pumpEventQueue();
    expect(launches.single.model, isNull);
    expect(launches.single.env, isNull);
    expect(environments, isEmpty);
    kernel.dispose();
  });

  test(
    'a provider gone since, Claude Code\'s own left out of the picker, '
    'falls back to the first upstream\'s model, as the picker shows',
    () async {
      await providers.setBuiltinHidden(true);
      final (:kernel, :launches, clis: _, :environments) = start(providers, {
        'model': '@removed/x',
      });
      kernel.prepare();
      await pumpEventQueue();
      expect(kernel.model.selected, '@gw/gpt-5');
      expect(launches.single.model, startsWith('gpt-5'));
      expect(environments.single.$1, 'gw');
      kernel.dispose();
    },
  );

  test('the model in use removed mid-conversation: the CLI started on it '
      'is let go, and the next message resumes on the model the picker '
      'shows, not on Claude Code\'s own left out of it (#164)', () async {
    await providers.setBuiltinHidden(true);
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@gw/gpt-5',
    });
    kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
    await pumpEventQueue();
    clis.last
      ..push({'type': 'system', 'subtype': 'init', 'session_id': 's1'})
      ..push({'type': 'result', 'subtype': 'success', 'is_error': false});
    await pumpEventQueue();

    await providers.save(
      _gateway.copyWith(
        models: [
          for (final model in _gateway.models)
            if (model.id != 'gpt-5') model,
        ],
      ),
    );
    await pumpEventQueue();
    // Its environment names the model removed for each of Claude Code's.
    expect(clis.first.closed, isTrue);
    expect(kernel.model.selected, '@gw/plain');

    kernel.send(const KernelTurn(id: 'u2', text: 'go on'));
    await pumpEventQueue();
    expect(launches, hasLength(2));
    expect(launches.last.resume, 's1');
    expect(launches.last.model, startsWith('plain'));
    expect(launches.last.env, isNotNull);
    expect(clis.last.users.single['uuid'], 'u2');
    kernel.dispose();
  });

  test('Antigravity ACP models offer no context size choice and use the '
      'window reported by ACP instead of picked values', () async {
    await providers.save(_agy);
    final (:kernel, :launches, :clis, environments: _) = start(providers, {
      'model': '@agy/gemini-4-neon',
      'context': '400000',
      modelSettingKey(KernelChoiceKind.context, '@agy/gemini-4-neon'): '400000',
    });
    final contextSize = (kernel as SelectsContextSize).contextSize;
    expect(contextSize.optionsFor('@agy/gemini-4-neon'), isEmpty);
    expect(contextSize.selected, isNull);
    expect(contextSize.selectedFor('@agy/gemini-4-neon'), isNull);
    // Before ACP reports its real window, do not fabricate 200K/400K.
    expect(kernel.contextWindow, 0);

    kernel.prepare();
    await pumpEventQueue();
    expect(launches.single.agy, isTrue);
    expect(launches.single.autocompact, isNull);

    // ACP reports the model's real 1M window.
    clis.single.push({
      'type': 'system',
      'subtype': 'context_usage',
      'usage': {
        'totalTokens': 224000,
        'maxTokens': 1000000,
        'categories': [
          {'name': 'Messages', 'tokens': 224000, 'kind': 'used'},
          {'name': 'Free space', 'tokens': 776000, 'kind': 'free'},
        ],
      },
    });
    await pumpEventQueue();
    expect(kernel.contextWindow, 1000000);
    expect(contextSize.selected, isNull);

    // Selecting a context size on an ACP model is ignored and does not restart.
    contextSize.select('@agy/gemini-4-neon', '400000');
    await pumpEventQueue();
    expect(contextSize.selected, isNull);
    kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
    await pumpEventQueue();
    expect(launches, hasLength(1));

    // Other providers keep their own context size choices unaffected.
    expect(contextSize.optionsFor('@gw/gpt-5'), isNotEmpty);
    expect(contextSize.selectedFor('@gw/gpt-5'), '400000');
    kernel.dispose();
  });

  test('switching to another provider or context size updates reported context '
      'window immediately and does not revert to the old window while the new '
      'process works before get_context_usage answers', () async {
    final dd = const ModelProvider(
      id: 'dd',
      name: 'DD',
      protocol: ProviderProtocol.openaiResponses,
      baseUrl: 'https://dd.example.com/v1',
      models: [ProviderModel(id: 'gpt-6.2-sol', contextWindow: 256000)],
    );
    await providers.save(dd);

    final launches = <ClaudeLaunch>[];
    final clis = <FakeCli>[];
    final kernel = ClaudeCodeKernel(
      MockKernels.claudeCode,
      KernelContext(
        cwd: '/p',
        settings: {
          'model': '@gw/gpt-5',
          modelSettingKey(KernelChoiceKind.context, '@gw/gpt-5'): '500000',
        },
      ),
      start: (launch) async {
        launches.add(launch);
        // Second process fails get_context_usage (e.g. timed out during turn).
        final cli = FakeCli(
          answers: launches.length == 1
              ? {
                  'get_context_usage': {
                    'totalTokens': 60000,
                    'maxTokens': 500000,
                    'categories': [
                      {'name': 'Messages', 'tokens': 60000, 'kind': 'used'},
                      {
                        'name': 'Autocompact buffer',
                        'tokens': 33000,
                        'kind': 'buffer',
                      },
                      {'name': 'Free space', 'tokens': 407000, 'kind': 'free'},
                    ],
                  },
                }
              : const {},
          refused: launches.length > 1 ? {'get_context_usage'} : const {},
        );
        clis.add(cli);
        return cli;
      },
      providers: providers,
      providerEnvironment: (provider, model) async => {
        'ANTHROPIC_BASE_URL': 'http://127.0.0.1:12345/p/${provider.id}',
      },
    );
    final usages = <ContextUsage>[];
    kernel.events.listen((event) {
      if (event is UsageReported) usages.add(event.usage);
    });

    kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
    await pumpEventQueue();
    expect(launches.single.autocompact, 500000);
    expect(usages.last.window, 500000);

    clis.last
      ..push({'type': 'system', 'subtype': 'init', 'session_id': 's1'})
      ..push({'type': 'result', 'subtype': 'success', 'is_error': false});
    await pumpEventQueue();

    // Switch to another provider's 256K model: meter updates immediately.
    kernel.model.select('@dd/gpt-6.2-sol');
    await pumpEventQueue();
    expect((kernel as SelectsContextSize).contextSize.selected, '256000');
    expect(usages.last.window, 256000);
    expect(
      usages.last.segments.firstWhere((s) => s.kind == ContextKind.free).tokens,
      256000 - 60000 - 33000,
    );

    // Send a message on the new provider: live assistant usage arrives while
    // get_context_usage fails/hasn't answered; window must stay 256K, not 500K.
    kernel.send(const KernelTurn(id: 'u2', text: 'keep working'));
    await pumpEventQueue();
    expect(launches, hasLength(2));
    expect(launches.last.autocompact, 256000);
    expect(launches.last.env?['CLAUDE_CODE_MAX_CONTEXT_TOKENS'], '256000');
    clis.last.push({
      'type': 'assistant',
      'message': {
        'id': 'm2',
        'model': 'gpt-6.2-sol',
        'usage': {'input_tokens': 64000, 'output_tokens': 200},
        'content': [
          {'type': 'text', 'text': 'working'},
        ],
      },
    });
    await pumpEventQueue();
    expect(usages.last.used, 64200);
    expect(usages.last.window, 256000);
    kernel.dispose();
  });

  test(
    'a context size change on the same provider still restarts on the next '
    'message even when the CLI stays in running state after result',
    () async {
      final (:kernel, :launches, :clis, environments: _) = start(providers, {
        'model': '@gw/gpt-5',
      });
      kernel.send(const KernelTurn(id: 'u1', text: 'hi'));
      await pumpEventQueue();
      expect(launches.single.autocompact, 400000);
      clis.last
        ..push({'type': 'system', 'subtype': 'init', 'session_id': 's1'})
        ..push({
          'type': 'system',
          'subtype': 'session_state_changed',
          'state': 'running',
        })
        ..push({'type': 'result', 'subtype': 'success', 'is_error': false});
      await pumpEventQueue();

      // Switch to another model on the same provider with a smaller window (128K).
      kernel.model.select('@gw/plain');
      await pumpEventQueue();
      expect((kernel as SelectsContextSize).contextSize.selected, '128000');

      kernel.send(const KernelTurn(id: 'u2', text: 'go on'));
      await pumpEventQueue();
      expect(clis.first.closed, isTrue);
      expect(launches, hasLength(2));
      expect(launches.last.resume, 's1');
      expect(launches.last.autocompact, 128000);
      expect(launches.last.env?['CLAUDE_CODE_MAX_CONTEXT_TOKENS'], '128000');
      kernel.dispose();
    },
  );

  test('a context size picked while the CLI is starting restarts it on the '
      'picked window', () async {
    final launches = <ClaudeLaunch>[];
    final ready = <Completer<void>>[];
    final kernel = ClaudeCodeKernel(
      MockKernels.claudeCode,
      const KernelContext(cwd: '/p', settings: {'model': '@gw/gpt-5'}),
      start: (launch) async {
        launches.add(launch);
        final started = Completer<void>();
        ready.add(started);
        await started.future;
        return FakeCli();
      },
      providers: providers,
      providerEnvironment: (provider, model) async => {
        'ANTHROPIC_BASE_URL': 'http://proxy/${provider.id}',
      },
    );
    kernel.prepare();
    await pumpEventQueue();
    expect(launches, hasLength(1));
    expect(launches.single.autocompact, 400000);

    (kernel as SelectsContextSize).contextSize.select('@gw/gpt-5', '256000');
    ready.first.complete();
    await pumpEventQueue();
    expect(launches, hasLength(2));
    expect(launches.last.autocompact, 256000);
    ready.last.complete();
    await pumpEventQueue();
    kernel.dispose();
  });
}
