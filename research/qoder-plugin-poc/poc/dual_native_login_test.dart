// QA only, on our private DBus and fresh temporary keyring. All credentials are synthetic.
import 'dart:io';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:baocode/models/plugins/plugin_account_vault.dart';
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/plugins/plugin_desktop_login.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/models/plugins/plugin_offline_channel.dart';
import 'account_to_agent_test.dart' show Services;

class Attempt implements PluginDesktopLoginOperation {
  Attempt(this.site,this.pat,this.services);
  final ModelPluginSite site;
  final bool pat;
  final Services services;
  String get domain=>site==ModelPluginSite.qoder?'qoder.com':'qoder.cn';
  @override String get authorizationUrl=>pat?'https://$domain/account/integrations':Uri.https(domain,'/device/selectAccounts',{'client_id':'synthetic-client','machine_id':machineId,'challenge_method':'S256','nonce':'test-nonce-1234567890','challenge':'a'*43}).toString();
  @override String get transactionId=>'test-transaction-1234567890';
  String get machineId=>'fixture-test-device';
  @override void cancel(){}
  @override Future<PluginDesktopLoginResult> get completion async {
    final ch=await services.create(site,pat?PluginOfflinePurpose.simulatedPat:PluginOfflinePurpose.simulatedAuth);
    final result=await ch.run() as PluginOfflineAuthResult;
    return PluginDesktopLoginResult(site:result.site,transactionId:transactionId,machineId:machineId,credential:PluginLoginCredential(site:result.site,uid:result.uid,machineId:machineId,expiresAtMillis:result.expiresAtMillis,deviceToken:pat?'':'synthetic-device',deviceRefresh:null,chatToken:result.syntheticToken,chatRefresh:null,deviceChat:false,patAuth:pat));
  }
}
void main(){
 for(final pat in [false,true])for(final site in ModelPluginSite.values){
  test('${site.wireName} ${pat?'PAT':'browser'} simulated callback, real keyring, restart, logout',()async{
    final env=Platform.environment;
    expect(env['KV'],startsWith('/root/plugin-keyring-check.JColq6lC/vault.'));
    expect(env['HOME'],'${env['KV']}/home');expect(env['GNOME_KEYRING_CONTROL'],'${env['KV']}/control');expect(env['DBUS_SESSION_BUS_ADDRESS'],startsWith('unix:'));
    final vault=PluginAccountVault();
    expect(await vault.store.read(site.wireName),isNull);
    final services=Services();
    addTearDown(() async {for(final p in services.children){await p.exitCode.timeout(const Duration(seconds:4));}});
    final steps=<String>[];
    Future<bool> confirm(ModelPluginSite s)async{steps.add('confirm');return s==site;}
    Future<bool> probe()async{steps.add('probe');return vault.checkAvailable();}
    Attempt create(ModelPluginSite s){steps.add('prepare');return Attempt(s,pat,services);}
    Future<bool> browser(String url)async{steps.add('fakeBrowser');return Uri.parse(url).host==(site==ModelPluginSite.qoder?'qoder.com':'qoder.cn');}
    final adapter=pat?PluginDesktopLoginAdapter.forPatTesting(approvedSites:{site},confirmPatUser:confirm,isSecureStorageAvailable:probe,operationFactory:create,openInBrowserProbe:browser):PluginDesktopLoginAdapter.forTesting(approvedClients:{site:const PluginDesktopLoginClient(clientId:'synthetic-client')},confirmUser:confirm,isSecureStorageAvailable:probe,operationFactory:create,openInBrowser:browser);
    PluginAccountManager manager(PluginAccountVault v)=>PluginAccountManager(secretStore:v.store,coordination:v.coordination,loginAdapter:adapter);
    final first=manager(vault);
    expect((await first.login(site)).status,PluginAccountStatus.connected);
    expect(steps,['confirm','probe','prepare',if(!pat)'fakeBrowser']);await first.close();
    final raw=(await vault.store.read(site.wireName))!;
    final record=jsonDecode(raw) as Map;
    expect(record.containsKey('pat'),isFalse);expect(raw.contains('pt-fixture'),isFalse);
    expect(record['version'],pat?2:1);expect(record['deviceToken']=='',pat);
    final second=manager(PluginAccountVault());
    expect((await second.restore(site)).status,PluginAccountStatus.connected);
    expect((await second.disconnect(site)).status,PluginAccountStatus.disconnected);
    expect(await vault.store.read(site.wireName),isNull);
    await second.close();
  });
 }
}
