import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;

import 'linux_plugin_sandbox.dart';
import 'model_plugin_transport.dart';
import 'node_runtime.dart';
import 'plugin_accounts.dart';
import 'plugin_catalog.dart';
import 'plugin_desktop_login.dart';
import 'qoder_login_http.dart';
import 'windows_plugin_sandbox.dart';

const _site = ModelPluginSite.qoder;
const _failed = PluginDesktopLoginException(
  PluginDesktopLoginFailure.operationFailed,
);

/// One desktop-confirmed international PAT login. The plugin runs the public
/// sign-in hook in a networkless child. The parent alone handles secrets and
/// chooses the destination, headers and body. No catalog or inference rights.
class QoderPatBridge {
  QoderPatBridge({
    required this.release,
    required this.runtime,
    required this.packageDirectory,
  }) : _http = QoderLoginHttp(),
       _loopback = false;

  @visibleForTesting
  QoderPatBridge.forTesting({
    required this.release,
    required this.runtime,
    required this.packageDirectory,
    required this._http,
  }) : _loopback = true;

  final PluginPackageRelease release;
  final NodeRuntimeFound runtime;
  final String packageDirectory;
  final QoderLoginHttp _http;
  final bool _loopback;

  Future<PluginDesktopLoginResult> exchange({
    required String pat,
    required String transactionId,
    required Future<void> cancelled,
  }) async {
    if (!_loopback && !pluginPatLoginApprovedSites.contains(_site)) {
      throw const PluginDesktopLoginException(
        PluginDesktopLoginFailure.notApproved,
      );
    }
    if (!identical(
          PluginPackageCatalog.builtIn.release(release.version),
          release,
        ) ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(transactionId) ||
        !isValidQoderPat(pat)) {
      throw _failed;
    }
    final stop = Completer<void>();
    ModelPluginProcess? child;
    void abort() {
      if (stop.isCompleted) return;
      stop.complete();
      child?.kill();
    }

    unawaited(
      cancelled.then<void>((_) => abort(), onError: (Object _) => abort()),
    );
    final timer = Timer(const Duration(seconds: 55), abort);
    void check() {
      if (stop.isCompleted) throw _failed;
    }

    Future<PluginDesktopLoginResult> run() async {
      await Future<void>.value();
      check();
      final dir = await Directory.systemTemp.createTemp('bao-pat-');
      try {
        final script = File(p.join(dir.path, 'host.mjs'));
        final host = await rootBundle.load('assets/model_plugins/host.mjs');
        final encoded = base64Encode(
          host.buffer.asUint8List(host.offsetInBytes, host.lengthInBytes),
        );
        // A trusted program, identical for every login. No user-controlled
        // material (including the transaction id) goes into this file or argv.
        await script.writeAsString(
          "import { startQoderPatLogin } from 'data:text/javascript;base64,$encoded';\nawait startQoderPatLogin();\n",
        );
        check();
        final process = child = await _launch(script);
        unawaited(process.stderr.drain<void>().catchError((Object _) {}));
        check();
        final result = await _perform(
          process,
          pat,
          transactionId,
          stop.future,
          check,
        );
        check();
        return result;
      } finally {
        final process = child;
        if (process != null) {
          process.kill();
          try {
            await process.exitCode.timeout(const Duration(seconds: 2));
          } on Object {
            /* best effort */
          }
        }
        try {
          await dir.delete(recursive: true);
        } on FileSystemException {
          /* no secrets in the script */
        }
      }
    }

    try {
      return await Future.any([
        run(),
        stop.future.then<PluginDesktopLoginResult>((_) => throw _failed),
      ]);
    } on Object {
      throw _failed;
    } finally {
      timer.cancel();
      abort();
    }
  }

  Future<ModelPluginProcess> _launch(File script) async {
    if (Platform.isLinux) {
      return ModelPluginProcess.fromProcess(
        await LinuxPluginSandbox().start(
          runtime: runtime,
          hostPath: script.path,
          packageDir: packageDirectory,
          version: release.version,
          site: _site.wireName,
        ),
      );
    }
    if (!Platform.isWindows) throw _failed;
    return WindowsPluginSandbox().launch(
      ModelPluginProcessSpec(
        nodeExecutable: runtime.executable,
        hostScriptPath: script.path,
        packageDirectory: packageDirectory,
        packageVersion: release.version,
        site: _site,
        workingDirectory: script.parent.path,
        environment: const {},
        maxFrameBytes: 8192,
        arguments: const [],
      ),
    );
  }

  Future<PluginDesktopLoginResult> _perform(
    ModelPluginProcess child,
    String pat,
    String id,
    Future<void> cancelled,
    void Function() check,
  ) async {
    Future<void> send(Map<String, Object> fields) {
      check();
      return child.write(utf8.encode('${jsonEncode({'id': id, ...fields})}\n'));
    }

    var bytes = 0;
    final frames = StreamIterator(
      child.stdout
          .map((chunk) {
            bytes += chunk.length;
            if (bytes > 16384) throw _failed;
            return chunk;
          })
          .transform(utf8.decoder)
          .transform(const LineSplitter()),
    );
    Future<Map<String, dynamic>> receive(String op, int fields) async {
      if (!await frames.moveNext()) throw _failed;
      check();
      final frame = jsonDecode(frames.current);
      if (frame is! Map<String, dynamic> ||
          frame.length != fields ||
          frame['id'] != id ||
          frame['op'] != op) {
        throw _failed;
      }
      return frame;
    }

    try {
      await send({'version': release.version});
      await receive('exchange', 2);
      final session = await _http.request(
        QoderLoginRoute.exchange,
        cancelled: cancelled,
        body: utf8.encode(jsonEncode({'personal_token': pat})),
      );
      check();
      final access =
          session['token'] ??
          session['device_token'] ??
          session['access_token'];
      final refresh = session['refresh_token'] ?? session['refreshToken'] ?? '';
      final expires = _expiry(session);
      if (access is! String ||
          !_safeToken(access, pat) ||
          refresh is! String ||
          (refresh.isNotEmpty && !_safeToken(refresh, pat))) {
        throw _failed;
      }
      await send({'op': 'exchange', 'expires': expires});
      await receive('identity', 2);
      final identity = await _http.request(
        QoderLoginRoute.identity,
        cancelled: cancelled,
        authorization: 'Bearer $access',
      );
      check();
      final rawId = identity['id'] ?? identity['user_id'] ?? identity['uid'];
      if (rawId is! String && rawId is! int) throw _failed;
      final uid = rawId.toString();
      if (!RegExp(r'^[a-zA-Z0-9._-]{1,128}$').hasMatch(uid) ||
          uid.contains(pat) ||
          uid == access ||
          uid == refresh) {
        throw _failed;
      }
      await send({'op': 'identity', 'uid': uid});
      final frame = await receive('complete', 5);
      final machine = frame['machineId'];
      if (frame['uid'] != uid ||
          frame['expires'] != expires ||
          machine is! String ||
          !RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ).hasMatch(machine)) {
        throw _failed;
      }
      if (await frames.moveNext() || await child.exitCode != 0) throw _failed;
      check();
      final credential = PluginLoginCredential(
        site: _site,
        uid: uid,
        machineId: machine,
        expiresAtMillis: expires,
        chatToken: access,
        chatRefresh: refresh.isEmpty ? null : refresh,
        patAuth: true,
        deviceToken: '',
        deviceRefresh: null,
        deviceChat: false,
      );
      if (validatePluginLoginCredential(
            _site,
            credential,
            DateTime.now().millisecondsSinceEpoch,
          ) !=
          null) {
        throw _failed;
      }
      return PluginDesktopLoginResult(
        site: _site,
        transactionId: id,
        machineId: machine,
        credential: credential,
      );
    } finally {
      await frames.cancel();
    }
  }
}

bool _safeToken(String token, String pat) =>
    token.isNotEmpty &&
    token.length <= 32768 &&
    !token.startsWith('pt-') &&
    !token.contains(pat) &&
    token.codeUnits.every((c) => c >= 33 && c <= 126);

// Require an explicit, usable absolute expiry. Do not accept a plugin's
// fallback lifetime for a missing or already expired server timestamp.
int _expiry(Map<String, dynamic> response) {
  final value = response['expire_time'] ?? response['expires_at'];
  final number = value is int
      ? value
      : value is String
      ? int.tryParse(value)
      : null;
  final millis = number != null && number > 0 && number <= 8640000000000000
      ? (number < 100000000000 ? number * 1000 : number)
      : value is String
      ? DateTime.tryParse(value)?.millisecondsSinceEpoch
      : null;
  if (millis == null || millis <= DateTime.now().millisecondsSinceEpoch) {
    throw _failed;
  }
  return millis;
}
