// QA only, run in the offline Linux sandbox. No browser, account or real network.
import assert from 'node:assert/strict';
import { networkInterfaces } from 'node:os';
const [root, version, site, scenario] = process.argv.slice(2);
assert.equal(root, '/plugin');
assert.equal(process.cwd(), '/work');
assert(Object.values(networkInterfaces()).flat().every(item => item.internal));
assert(['qoder', 'qoder-cn'].includes(site));
const cn = site === 'qoder-cn';
const web = cn ? 'https://qoder.cn' : 'https://qoder.com';
const openapi = cn ? 'https://openapi.qoder.com.cn' : 'https://openapi.qoder.sh';
const device = scenario === 'device';
assert(!device || cn);
const calls = [];
let loginUrl;
let listing = false;
let rejected = 0;
globalThis.fetch = async (input, init = {}) => {
  if (listing) {
    rejected++;
    throw new Error('simulated directory outage');
  }
  const url = new URL(input);
  const method = init.method ?? 'GET';
  calls.push([url.origin === openapi, method, url.pathname]);
  if (url.origin !== openapi) throw new Error('wrong site');
  switch (url.pathname) {
    case '/api/v1/deviceToken/poll':
      if (!loginUrl || url.searchParams.get('nonce') !== loginUrl.searchParams.get('nonce')) throw new Error('wrong flow');
      return Response.json({user_id:'example-user', token:'fixture-device', refresh_token:'fixture-device-refresh', expires_in:86400000});
    case '/api/v1/me/jobToken':
      return device ? Response.json({}, {status:403}) : Response.json({token:'fixture-job', refresh_token:'fixture-job-refresh', expires_in:86400000});
    case '/api/v1/userinfo':
      return Response.json({email:'fixture@example.invalid'});
    default:
      throw new Error('unexpected operation');
  }
};
const module = await import('/plugin/opencode.mjs');
const plugin = await module[cn ? 'QoderCNAuthPlugin' : 'QoderAuthPlugin']({});
const config = {provider:{[site]:{}}};
await plugin.config(config);
const provider = config.provider[site];
const [method] = plugin.auth.methods;
assert.equal(method.type, 'oauth');
assert.equal(method.prompts, undefined);
const flow = await method.authorize();
assert.equal(flow.method,'auto');
loginUrl = new URL(flow.url);
assert.equal(loginUrl.origin,web);
assert.equal(loginUrl.pathname,'/device/selectAccounts');
assert(loginUrl.searchParams.get('nonce'));
assert.equal(calls.length,0);
const result = await flow.callback();
assert.deepEqual(calls,[[true,'GET','/api/v1/deviceToken/poll'],[true,'POST','/api/v1/me/jobToken'],[true,'GET','/api/v1/userinfo']]);
assert.equal(result.type,'success');
assert.equal(result.uid,'example-user');
assert.equal(result.access,device ? 'fixture-device' : 'fixture-job');
assert.equal(result.refresh,device ? 'fixture-device-refresh' : 'fixture-job-refresh');
assert.equal(result.deviceRefresh,'fixture-device-refresh');
assert.equal(!!result.deviceChat,device);
assert.equal(result.machineId, loginUrl.searchParams.get('machine_id'));
const auth = {...result, type:'oauth'};
assert.equal(typeof (await plugin.auth.loader(async () => auth)).fetch,'function');
listing = true;
const catalog = await plugin.provider.models(provider,{auth});
assert(rejected > 0);
assert.equal(catalog, provider.models);
assert(Object.keys(catalog).length > 0);
const empty = Object.freeze({});
const probe = await plugin.provider.models({...provider, models:empty},{auth});
assert.equal(probe,empty);
console.log(`${version} ${site} ${scenario}: simulated sign-in; outage returned defaults (${Object.keys(catalog).length}); empty sentinel detected`);
