import fs from 'node:fs';
let step='stat';
try {
  const dir=fs.realpathSync('/plugin');
  const pkg=JSON.parse(fs.readFileSync(`${dir}/package.json`, 'utf8'));
  console.log(pkg.name,pkg.main,pkg.version);
  step='import';
  const mod=await import('file:///plugin/opencode.mjs');
  step='factory';
  const plugin=await mod.QoderAuthPlugin({});
  step='config';
  const cfg={provider:{qoder:{}}};
  await plugin.config(cfg);
  const models=await plugin.provider.models(cfg.provider.qoder,{auth:null});
  console.log('models',Object.keys(models).length);
} catch(e) {console.log(step,e.name,e.code,e.message?.slice(0,240));process.exitCode=1;}
