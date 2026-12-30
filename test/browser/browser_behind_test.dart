// The tools in a tab the user is not at: opened behind theirs, its page kept
// awake while an agent uses it; and text typed key by key. With an extension
// from before all this too. The browser is played here, as its host connects
// (browser_bridge_test).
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

  /// The most bytes one message of BaoCode's was.
  var longest = 0;

  /// What the browser says of its tab, beyond the rest.
  var of7 = <String, Object?>{};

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
          {
            'tabId': 7,
            'title': 'A page',
            'url': 'https://example.com/',
            ...of7,
          },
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

  /// An extension connecting, saying [hello] of itself.
  Future<void> connect(Map<String, Object?> hello) async {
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
        if (length > longest) longest = length;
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
    send({'type': 'hello', ...hello});
    while (bridge.browsers.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  setUp(() async {
    asked.clear();
    longest = 0;
    of7 = {};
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
    await connect({'browser': 'Google Chrome'});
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

  Future<void> until(bool Function() done) async {
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (!done() && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(done(), isTrue);
  }

  test('a tab behind is brought in front to watch the user in it', () async {
    Future<void> watch() async {
      final answered = call('browser_watch', {'tabId': 7, 'task': 'Sign in'});
      await until(() => BrowserWatching.current.value != null);
      BrowserWatching.current.value!.finish();
      await answered;
    }

    of7 = {'active': true};
    await watch();
    expect(of('tabs.activate'), isEmpty, reason: 'in front already');

    of7 = {'active': false};
    await watch();
    expect(of('tabs.activate').single['tabId'], 7);
  });

  test('an extension of before: what is too big for it is not sent, and '
      'pages open behind all the same', () async {
    // One with no capability is asked nothing new.
    await call('browser_tabs', const {});
    expect(of('configure'), isEmpty);

    // The store's 0.2.1: it takes configure, but no parts.
    host.destroy();
    await until(() => bridge.browsers.isEmpty);
    asked.clear();
    await connect({
      'browser': 'Google Chrome',
      'version': '0.2.1',
      'capabilities': ['cdp.session', 'call', 'subscribe', 'configure'],
    });
    await call('browser_open', {'url': 'https://example.com/'});
    expect(of('configure'), hasLength(1));
    expect(of('tabs.create').single['active'], isFalse);
    expect(of('Emulation.setFocusEmulationEnabled').single['enabled'], isTrue);
    // It passes on the screencast's pictures: let be.
    send({
      'type': 'event',
      'event': 'cdp',
      'tabId': 7,
      'method': 'Page.screencastFrame',
      'params': {'data': '', 'sessionId': 1},
    });

    // A mock of more than a browser takes at once: the request goes on as
    // it was, rather than the browser let the host go.
    await call('browser_intercept', {
      'tabId': 7,
      'action': 'mock',
      'url': '*',
      'body': 'x' * (1 << 20),
    });
    send({
      'type': 'event',
      'event': 'cdp',
      'tabId': 7,
      'method': 'Fetch.requestPaused',
      'params': {
        'requestId': 'r1',
        'resourceType': 'XHR',
        'request': {
          'url': 'https://example.com/a',
          'method': 'GET',
          'headers': <String, Object?>{},
        },
      },
    });
    await until(() => of('Fetch.continueRequest').isNotEmpty);
    expect(of('Fetch.fulfillRequest'), isEmpty);
    expect(longest, lessThanOrEqualTo(1 << 20));
    expect(bridge.browsers, hasLength(1), reason: 'still connected');
    await call('browser_press', {'tabId': 7, 'key': 'Tab'});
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
