// The tools in a tab the user is not at: opened behind theirs, its page kept
// awake while an agent uses it; and text typed key by key. The browser is
// played here, as its host connects (browser_bridge_test).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:baocode/browser/browser_bridge.dart';
import 'package:baocode/browser/browser_records.dart';
import 'package:baocode/browser/browser_tools.dart';
import 'package:baocode/kernel/claude_code/claude_sdk_tools.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final bridge = BrowserBridge.instance;
  late Socket host;

  /// What BaoCode asked, the protocol's commands by their own names.
  final asked = <(String, Map)>[];

  void send(Map<String, Object?> message) {
    final body = utf8.encode(jsonEncode(message));
    final length = ByteData(4)..setUint32(0, body.length, Endian.little);
    host
      ..add(length.buffer.asUint8List())
      ..add(body);
  }

  void answer(Object? id, Object? result) => send({'id': id, 'result': result});

  void received(Map message) {
    final params = message['params'] as Map;
    final id = message['id'];
    if (message['method'] != 'cdp') {
      asked.add((message['method'] as String, params));
      answer(id, switch (message['method']) {
        'tabs.create' => {'tabId': 7},
        'tabs.list' => [
          {'tabId': 7, 'title': 'A page', 'url': 'https://example.com/'},
        ],
        _ => null,
      });
      return;
    }
    final method = params['method'] as String;
    asked.add((method, params['params'] as Map));
    switch (method) {
      case 'Page.navigate':
        answer(id, null);
        send({
          'type': 'event',
          'event': 'cdp',
          'tabId': 7,
          'method': 'Page.loadEventFired',
          'params': <String, Object?>{},
        });
      case 'Runtime.evaluate':
        final script = '${(params['params'] as Map)['expression']}';
        answer(id, {
          'result': {
            'value': script.contains('__bao.settling()')
                ? ['complete', 1000, 'https://example.com/']
                : script.contains('__bao.state()')
                ? {'url': 'https://example.com/', 'title': 'A page'}
                : 'complete',
          },
        });
      default:
        answer(id, <String, Object?>{});
    }
  }

  setUp(() async {
    asked.clear();
    final temp = Directory.systemTemp.createTempSync('bao-');
    addTearDown(() => temp.deleteSync(recursive: true));
    BrowserBridge.socketFolder = temp.path;
    BrowserBridge.home = temp.path;
    final loopback = BrowserBridge.loopback;
    BrowserBridge.loopback = true;
    final awakeFor = BrowserRecords.awakeFor;
    addTearDown(() async {
      BrowserTools.unregister();
      host.destroy();
      await bridge.stop();
      BrowserBridge.loopback = loopback;
      BrowserBridge.home = null;
      BrowserBridge.socketFolder = null;
      BrowserRecords.awakeFor = awakeFor;
    });
    await bridge.start();
    final [port, token] = File(BrowserBridge.portPath)
        .readAsStringSync()
        .split(' ');
    host = await Socket.connect(InternetAddress.loopbackIPv4, int.parse(port));
    final buffer = BytesBuilder();
    host.listen((data) {
      buffer.add(data);
      final bytes = buffer.takeBytes();
      var at = 0;
      while (bytes.length - at >= 4) {
        final length = ByteData.sublistView(
          bytes,
          at,
        ).getUint32(0, Endian.little);
        if (bytes.length - at - 4 < length) break;
        received(
          jsonDecode(utf8.decode(bytes.sublist(at + 4, at + 4 + length)))
              as Map,
        );
        at += 4 + length;
      }
      buffer.add(bytes.sublist(at));
    });
    send({
      'type': 'hello',
      'origin': 'chrome-extension://${BrowserBridge.extensionIds.first}/',
      'token': token,
    });
    send({'type': 'hello', 'browser': 'Google Chrome'});
    while (bridge.browsers.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    BrowserTools.register();
  });

  Future<Map> call(String name, Map<String, Object?> input) async {
    final answer = await ClaudeSdkTools.handle({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/call',
      'params': {'name': name, 'arguments': input},
    }, const ClaudeSdkCall(cwd: '/'));
    final result = answer['result'] as Map;
    expect(result['isError'], isNot(true), reason: '$name: $result');
    return result;
  }

  List<Map> of(String method) => [
    for (final (name, params) in asked)
      if (name == method) params,
  ];

  test('a page opens behind the user\'s, awake; in front to show it', () async {
    await call('browser_open', {'url': 'https://example.com/'});
    expect(of('tabs.create').single['active'], isFalse);
    final order = [for (final (name, _) in asked) name];
    expect(
      order.indexOf('Emulation.setFocusEmulationEnabled'),
      inExclusiveRange(0, order.indexOf('Page.navigate')),
    );

    asked.clear();
    await call('browser_open', {'url': 'https://example.com/', 'show': true});
    expect(of('tabs.create').single['active'], isTrue);

    await call('browser_tabs', {'show': 7});
    expect(of('tabs.activate').single['tabId'], 7);
  });

  test('a page is awake from its use to a while after', () async {
    BrowserRecords.awakeFor = const Duration(milliseconds: 300);
    List<Object?> told() {
      final awake = [
        for (final params in of('Emulation.setFocusEmulationEnabled'))
          params['enabled'],
      ];
      // Drawn too, as long as it is awake.
      expect([
        for (final (name, _) in asked)
          if (name.endsWith('Screencast')) name == 'Page.startScreencast',
      ], awake);
      return awake;
    }

    // Reading what was kept wakes nothing.
    await call('browser_console', {'tabId': 7});
    expect(told(), isEmpty);
    await call('browser_press', {'tabId': 7, 'key': 'Tab'});
    await call('browser_press', {'tabId': 7, 'key': 'Tab'});
    expect(told(), [true]);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(told(), [true, false]);
    await call('browser_press', {'tabId': 7, 'key': 'Tab'});
    expect(told(), [true, false, true]);
  });

  test('text goes in at once, or key by key', () async {
    await call('browser_type', {'tabId': 7, 'text': 'aB'});
    expect(of('Input.insertText').single['text'], 'aB');
    expect(of('Input.dispatchKeyEvent'), isEmpty);

    asked.clear();
    await call('browser_type', {'tabId': 7, 'text': 'aB? 你好\n1', 'keys': true});
    expect(
      [
        for (final (name, params) in asked)
          if (name == 'Input.insertText')
            params['text']
          else if (name == 'Input.dispatchKeyEvent' &&
              params['type'] == 'keyDown')
            (
              params['text'],
              params['code'],
              params['windowsVirtualKeyCode'],
              params['modifiers'],
            ),
      ],
      [
        ('a', 'KeyA', 65, 0),
        ('B', 'KeyB', 66, 8),
        ('?', 'Slash', 191, 8),
        (' ', 'Space', 32, 0),
        '你好\n',
        ('1', 'Digit1', 49, 0),
      ],
    );
  });
}
