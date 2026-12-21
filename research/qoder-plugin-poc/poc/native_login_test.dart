// Only the private GNOME Keyring is real. No service endpoints or browsers are invoked.
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:baocode/models/plugins/plugin_account_vault.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/plugins/plugin_desktop_login.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart';

class TestAttempt implements PluginDesktopLoginOperation {
  TestAttempt(this.site);
  final ModelPluginSite site;
  @override String get authorizationUrl=>Uri.https(site==ModelPluginSite.qoder?'qoder.com':'qoder.cn','/device/selectAccounts',{'client_id':'synthetic-client','machine_id':machineId,'challenge_method':'S256','nonce':'test-nonce-1234567890','challenge':'a'*43}).toString();
  @override String get transactionId=>'test-transaction-1234567890';
  String get machineId=>'fixture-test-device';
  @override void cancel(){}
  @override Future<PluginDesktopLoginResult> get completion async => PluginDesktopLoginResult(site:site,transactionId:transactionId,machineId:machineId,credential:PluginLoginCredential(site:site,uid:'fixture-user-${site.wireName}',machineId:machineId,expiresAtMillis:DateTime.now().millisecondsSinceEpoch+3600000,deviceToken:'fixture-device',deviceRefresh:'fixture-device-refresh',chatToken:'fixture-chat',chatRefresh:'fixture-chat-refresh',deviceChat:false));
}
void main(){
 for(final site in ModelPluginSite.values){
  test('${site.wireName} desktop login adapter, private keyring, restart and disconnect',()async{
    final env=Platform.environment;
    expect(env['KV'],startsWith('/root/plugin-keyring-check.JColq6lC/vault.'));
    expect(env['HOME'],'${env['KV']}/home');expect(env['GNOME_KEYRING_CONTROL'],'${env['KV']}/control');expect(env['DBUS_SESSION_BUS_ADDRESS'],startsWith('unix:'));
    final vault=PluginAccountVault();
    expect(await vault.store.read(site.wireName),isNull);
    final steps=<String>[];
    final adapter=PluginDesktopLoginAdapter.forTesting(approvedClients:{site:const PluginDesktopLoginClient(clientId:'synthetic-client')},
      confirmUser:(s)async{steps.add('confirm');return s==site;},
      isSecureStorageAvailable:()async{steps.add('probe');return vault.checkAvailable();},
      operationFactory:(s){steps.add('prepare');return TestAttempt(s);},
      openInBrowser:(url)async{steps.add('fakeBrowser');return Uri.parse(url).host==(site==ModelPluginSite.qoder?'qoder.com':'qoder.cn');});
    PluginAccountManager manager(PluginAccountVault v)=>PluginAccountManager(secretStore:v.store,coordination:v.coordination,loginAdapter:adapter);
    final first=manager(vault);
    expect((await first.login(site)).status,PluginAccountStatus.connected);
    expect(steps,['confirm','probe','prepare','fakeBrowser']);await first.close();
    final second=manager(PluginAccountVault());
    expect((await second.restore(site)).status,PluginAccountStatus.connected);
    expect((await second.disconnect(site)).status,PluginAccountStatus.disconnected);
    expect(await vault.store.read(site.wireName),isNull);
    await second.close();
  });
 }
}
