import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../baocode/lib/models/proxy/translate/openai_chat_request.dart';
import '../../baocode/lib/models/proxy/translate/openai_chat_response.dart';

void check(bool ok, String message) {
  if (!ok) throw StateError(message);
}

Future<void> main(List<String> args) async {
  final version = args.first;
  final host = await Process.start(args[1], args.sublist(2));
  final errors = stderr.addStream(host.stderr);
  final events = StreamIterator(
    host.stdout.transform(utf8.decoder).transform(const LineSplitter()),
  );
  Future<Map> read() async {
    if (!await events.moveNext().timeout(const Duration(seconds: 7))) {
      throw StateError('host closed: ${await host.exitCode}');
    }
    return jsonDecode(events.current) as Map;
  }

  void send(Object x) => host.stdin.writeln(jsonEncode(x));
  try {
    for (final site in ['qoder', 'qoder-cn']) {
      final info = await read();
      check(
        info['site'] == site &&
            info['version'] == version &&
            info['event'] == 'ready',
        'bad handshake: $info',
      );
      final messages = <Map>[
        {'role': 'user', 'content': 'Look up demo.'},
      ];
      for (final turn in [1, 2]) {
        final request = {
          'model': 'efficient',
          'stream': true,
          'max_tokens': 512,
          'messages': messages,
          'tools': [
            {
              'name': 'lookup',
              'description': 'Read the synthetic fixture only.',
              'input_schema': {
                'type': 'object',
                'properties': {
                  'key': {'type': 'string'},
                },
                'required': ['key'],
              },
            },
          ],
        };
        final chat = convertClaudeRequestToOpenAI('efficient', request, true);
        chat['stream_options'] = {'include_usage': true};
        send(chat);
        final translator = OpenAIChatResponseTranslator(request);
        String remainder = '', text = '', argsText = '';
        bool early = false, done = false;
        Map? tool, usage;
        String? stop;
        int stops = 0;
        while (true) {
          final part = await read();
          if (part['event'] == 'end') {
            check(part['turn'] == turn, 'bad turn');
            break;
          }
          check(part['event'] == 'data', 'bad stream message');
          final lines = (remainder + (part['data'] as String)).split('\n');
          remainder = lines.removeLast();
          for (final line in lines) {
            if (line.trim() == 'data: [DONE]') done = true;
            for (final frame in translator.convert(line)) {
              for (final s in const LineSplitter().convert(frame)) {
                if (!s.startsWith('data:')) continue;
                final e = jsonDecode(s.substring(5)) as Map;
                final delta = e['delta'];
                if (e['content_block']?['type'] == 'tool_use') {
                  check(tool == null, 'duplicate tool');
                  tool = e['content_block'];
                }
                if (delta?['type'] == 'input_json_delta')
                  argsText += delta['partial_json'] as String;
                if (delta?['type'] == 'text_delta')
                  text += delta['text'] as String;
                if (e['type'] == 'message_stop') stops++;
                if (e['type'] == 'message_delta') {
                  stop = delta['stop_reason'];
                  usage = e['usage'];
                }
              }
            }
          }
          if (turn == 2 && text == '结果是' && !done && !early) {
            send({'ack': 'text-visible'});
            early = true;
          }
        }
        check(done && stops == 1 && remainder.isEmpty, 'SSE framing $turn');
        check(
          usage?['input_tokens'] == 8 &&
              usage?['cache_read_input_tokens'] == 32 &&
              usage?['output_tokens'] == 7,
          'token mismatch: $usage',
        );
        if (turn == 1) {
          check(
            text == '查一下。' &&
                stop == 'tool_use' &&
                tool?['name'] == 'lookup' &&
                tool?['id'] == 'call_1',
            'tool round: $text $stop $tool',
          );
          final input = jsonDecode(argsText);
          check(input['key'] == 'demo', 'tool arguments mismatch');
          messages.add({
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': text},
              {...tool!, 'input': input},
            ],
          });
          // Never dispatch a real tool. The answer is local and constant.
          messages.add({
            'role': 'user',
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': tool['id'],
                'content': '42',
              },
            ],
          });
        } else {
          check(
            early && text == '结果是42。' && stop == 'end_turn' && tool == null,
            'text round: $early $text $stop',
          );
        }
      }
      stdout.writeln(
        jsonEncode({
          ...info,
          'check': 'pass',
          'rounds': 2,
          'earlyText': true,
          'toolResult': true,
          'usage': {'uncached': 8, 'cached': 32, 'output': 7},
        }),
      );
    }
    await host.stdin.close();
    check(!await events.moveNext(), 'trailing response');
    check(await host.exitCode == 0, 'host exit status');
    await errors;
  } finally {
    host.kill();
    await events.cancel();
  }
}
