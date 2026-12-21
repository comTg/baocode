// External QA only; requires private mount namespace and a synthetic process in place of secret-tool.
import 'dart:async';
import 'dart:io';
import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/plugins/plugin_credential_store.dart';
import 'package:flutter_test/flutter_test.dart';

class Login implements PluginAccountLoginAdapter {
  String who = 'fixture-account';
  @override
  Future<PluginLoginCredential> authorize({required ModelPluginSite site,required PluginLoginCancellation cancellation}) async => PluginLoginCredential(
    site:site, uid: who, machineId: 'fixture-machine',
    deviceRefresh: 'fixture-device-refresh', chatRefresh: 'fixture-chat-refresh',
    expiresAtMillis: DateTime.now().add(const Duration(hours:1)).millisecondsSinceEpoch,
    deviceToken: 'fixture-device', chatToken:'fixture-chat', deviceChat:false,
  );
}
void main() {
  const site = ModelPluginSite.qoder;
  const other = ModelPluginSite.qoderCn;
  setUp(() {
    expect(Platform.environment['BAOCODE_QA_SENTINEL'],'fixture-only');
    expect(File('/usr/bin/secret-tool').readAsStringSync().contains('Local QA command stand-in'),isTrue);
  });
  test('account, pipe and isolated mock service: both sites, restart, disconnect',() async {
    final login=Login();
    PluginAccountManager manager()=>PluginAccountManager(secretStore:createPluginCredentialStore(),loginAdapter:login);
    final first=manager();
    for(final s in ModelPluginSite.values){
      expect((await first.login(s)).status,PluginAccountStatus.connected);
    }
    await first.close();
    final again=manager();
    expect((await again.restoreAll()).values.every((s)=>s.status==PluginAccountStatus.connected),isTrue);
    expect((await again.disconnect(site)).status,PluginAccountStatus.disconnected);
    expect((await again.restore(other)).status,PluginAccountStatus.connected);
    expect((await again.disconnect(other)).status,PluginAccountStatus.disconnected);
    await again.close();
  });
  test('process runner handles missing record twice, exact max payload and interrupted saves',() async {
    final store=createPluginCredentialStore();
    await store.delete(site.wireName);
    await store.delete(site.wireName);
    final raw='fixture-'.padRight(65536,'z');
    await store.write(site.wireName,raw);
    expect((await store.read(site.wireName))==raw,isTrue);
    await expectLater(store.write(site.wireName,'fixture-fail'),throwsA(predicate((e)=>!e.toString().contains('fixture-'))));
    expect((await store.read(site.wireName))==raw,isTrue);
    await store.delete(site.wireName);
  });
  test('no account replacement when reopening without manual restore',() async {
    final login=Login();
    PluginAccountManager manager()=>PluginAccountManager(secretStore:createPluginCredentialStore(),loginAdapter:login);
    final first=manager();
    expect((await first.login(site)).status,PluginAccountStatus.connected);
    await first.close();
    login.who='fixture-replacement';
    final again=manager();
    final result=await again.login(site);
    await again.disconnect(site);
    await again.close();
    expect(result.failure,PluginAccountFailure.identityMismatch);
  });
}
