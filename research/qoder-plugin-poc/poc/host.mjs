// Offline only. No login, no stored account, no callbacks to a real service.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createInterface } from 'node:readline';
import { pathToFileURL } from 'node:url';

const [dir, version] = process.argv.slice(2);
assert.equal(process.getuid(), 65534);
const pkg = JSON.parse(readFileSync(`${dir}/package.json`, 'utf8'));
assert.equal(pkg.name, '@magpie-community/opencode-qoder-auth');
assert.equal(pkg.version, version);
assert.equal(pkg.main, './opencode.mjs');
let site, turn, chatCount, listCount, release;
const send = x => console.log(JSON.stringify(x));
const wire = body => `data:${JSON.stringify({statusCodeValue:200,body:typeof body==='string'?body:JSON.stringify(body)})}\n\n`;
const chunk = (delta,finish_reason) => wire({object:'chat.completion.chunk',choices:[{index:0,delta,finish_reason}]});
const end = reason => chunk({},reason) + wire({choices:[],usage:{prompt_tokens:40,completion_tokens:7,total_tokens:47,prompt_tokens_details:{cached_tokens:32}}}) + wire('[DONE]');
const call = (fn, id) => chunk({tool_calls:[{index:0, ...(id ? {id,type:'function'} : {}), function:fn}]});
const encoder = new TextEncoder();
// Synthetic provider responses, based on the public test fixtures. Never inspect credentials.
globalThis.fetch = async input => {
  const path = new URL(input.url ?? input).pathname;
  if (path.endsWith('/model/list')) {
    listCount++;
    return Response.json({chat:[{key:'efficient', display_name:'Efficient',enable:true},{key:`demo-${site}`,display_name:'Offline demo',enable:true}]});
  }
  assert.ok(path.endsWith('/agent_chat_generation'), 'Unexpected offline request');
  chatCount++;
  const body = new ReadableStream({start(c) {
    const write = s => c.enqueue(encoder.encode(s));
    if (turn === 1) {
      write(chunk({content:'查一下。'}) + call({name:'lookup',arguments:'{"key":'},'call_1') + call({arguments:'"demo"}'}) + end('tool_calls'));
      c.close();
    } else {
      write(chunk({content:'结果是'}));
      // A non-streaming bridge would block waiting for the rest here.
      release = () => { write(chunk({content:'42。'}) + end('stop')); c.close(); };
    }
  }});
  return new Response(body,{headers:{'Content-Type':'text/event-stream'}});
};
const plugins = await import(pathToFileURL(`${dir}/${pkg.main}`).href);
const input = createInterface({input:process.stdin,crlfDelay:Infinity})[Symbol.asyncIterator]();
async function receive() {
  const {value, done} = await input.next();
  assert.ok(!done, 'host input closed');
  return JSON.parse(value);
}
for (const [id, factory] of [['qoder',plugins.QoderAuthPlugin],['qoder-cn',plugins.QoderCNAuthPlugin]]) {
  site=id; turn=0; listCount=0; chatCount=0;
  const fixture = {type:'oauth',access:'fixture-only',refresh:'fixture-only',accountId:'demo@example.invalid',uid:'demo',machineId:'fixture-only',expires:Date.now()+3600000};
  const hooks = await factory({client:{auth:{set:async()=>{ throw Error('unexpected auth write'); }}}});
  assert.equal(hooks.auth.provider,site);
  const cfg = {};
  await hooks.config(cfg);
  const provider=cfg.provider[site];
  const base = await hooks.provider.models(provider,{});
  assert.ok(Object.keys(base).length && !base[`demo-${site}`]);
  const catalog = await hooks.provider.models(provider,{auth:fixture});
  assert.ok(listCount && catalog[`demo-${site}`], 'model catalog is a fallback');
  const loader = await hooks.auth.loader(async()=>fixture);
  assert.equal(typeof loader.fetch,'function');
  send({event:'ready',site,version,loginMethods:hooks.auth.methods.length,usageHook:typeof hooks.auth.usage==='function',offlineDefaults:Object.keys(base).length,fixtureModels:Object.keys(catalog)});
  for (turn=1;turn<=2;turn++) {
    const chat=await receive();
    assert.equal(chat.model,'efficient');
    assert.equal(chat.stream,true);
    assert.equal(chat.tools[0].function.name,'lookup');
    if(turn===2){
      const messages=chat.messages;
      assert.equal(messages.at(-1).role,'tool');
      assert.equal(messages.at(-1).tool_call_id,'call_1');
      assert.equal(messages.at(-1).content,'42');
      assert.equal(messages.at(-2).tool_calls[0].id,'call_1');
    }
    const res=await loader.fetch('https://fixture.invalid/v1/chat/completions',{method:'POST',body:JSON.stringify(chat),headers:{'Content-Type':'application/json'}});
    assert.equal(res.status,200);
    let early=false;
    for await (const data of res.body.pipeThrough(new TextDecoderStream())) {
      send({event:'data',data});
      if(turn===2 && !early && data.includes('结果是')) {
        early=true;
        assert.equal((await receive()).ack,'text-visible');
        release();
      }
    }
    assert.equal(chatCount,turn);
    if(turn===2) assert.ok(early);
    send({event:'end',turn});
  }
}
input.return();
