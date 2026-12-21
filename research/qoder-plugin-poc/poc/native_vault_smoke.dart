// Run on Windows only with a fresh data root; on Linux only under our private keyring harness.
import 'dart:io';
import 'dart:convert';
import 'package:baocode/models/plugins/plugin_account_vault.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart';
import 'package:baocode/platform/data_dir.dart';

void check(bool ok, String reason){if(!ok)throw StateError(reason);}
Future<void> main() async {
  if(Platform.isLinux){
    final env=Platform.environment;
    check(env['KV']?.startsWith('/root/plugin-keyring-check.JColq6lC/vault.')==true && env['HOME']=='${env['KV']}/home' && env['DBUS_SESSION_BUS_ADDRESS']?.startsWith('unix:')==true && env['GNOME_KEYRING_CONTROL']=='${env['KV']}/control','private keyring required');
  } else if (!Platform.isWindows){throw StateError('unsupported');}
  final tmp=Directory.systemTemp.createTempSync('vault-validation-');
  DataDirectory.current=DataDirectory(tmp.path);
  final vault=PluginAccountVault();
  final store=vault.store;
  try {
    for(final site in ModelPluginSite.values){
      check(await store.read(site.wireName)==null,'not isolated');
    }
    check(await vault.checkAvailable(),'initial probe failed');
    for(final site in ModelPluginSite.values){
      await store.write(site.wireName,'fixture-${site.wireName}-甲');
    }
    check((await Future.wait([vault.checkAvailable(),PluginAccountVault().checkAvailable()])).every((e)=>e),'concurrent self checks failed');
    final second=PluginAccountVault();
    for(final site in ModelPluginSite.values){
      final id=site.wireName;
      check(await second.store.read(id)=='fixture-$id-甲','probe changed record');
      await second.store.write(id,'fixture-$id-乙');
      check(await store.read(id)=='fixture-$id-乙','reopen failed');
      await vault.coordination.withSiteLock(site,(lock)async{check(await lock.readMetadata()==null,'unexpected account metadata');});
    }
    final files=tmp.listSync(recursive:true,followLinks:false).whereType<File>().toList();
    if(Platform.isWindows){
      check(files.where((f)=>f.path.endsWith('.dpapi')).length==2,'unexpected DPAPI files');
      for(final file in files){check(!latin1.decode(file.readAsBytesSync()).contains('fixture-'),'plaintext found');}
    }else{check(files.isEmpty,'unexpected user data file');}
    for(final site in ModelPluginSite.values){
      await store.delete(site.wireName);
      check(await store.read(site.wireName)==null,'still present');
      await store.delete(site.wireName);
    }
    print('${Platform.operatingSystem}: native check, concurrent probes, independent site records, replacement, locks and cleanup passed');
  }finally{await tmp.delete(recursive:true);}
}
