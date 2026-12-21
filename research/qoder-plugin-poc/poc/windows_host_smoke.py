"""Manual Windows-only negative/positive tests for the offline helper. No accounts or public network."""
import ctypes as c
from ctypes import wintypes as w
from pathlib import Path
import hashlib, json, os, socket, subprocess, sys, tempfile, threading, queue
from contextlib import closing

assert sys.flags.isolated and sys.platform == 'win32'
helper, node, host = (Path(s).resolve(strict=True) for s in sys.argv[1:4])
assert hashlib.sha256(node.read_bytes()).hexdigest() == '48d1892809ac34d21aed7b21b3fbf6d6a4273b34a6637215e02f2d8fcefcb38e'
k = c.WinDLL('kernel32',use_last_error=True)
a = c.WinDLL('advapi32',use_last_error=True)
k.OpenProcess.restype = w.HANDLE
k.OpenProcess.argtypes = [w.DWORD,w.BOOL,w.DWORD]
k.CloseHandle.argtypes = [w.HANDLE]
k.WaitForSingleObject.argtypes = [w.HANDLE,w.DWORD]
a.OpenProcessToken.argtypes = [w.HANDLE,w.DWORD,c.POINTER(w.HANDLE)]
a.GetTokenInformation.argtypes = [w.HANDLE,c.c_int,c.c_void_p,w.DWORD,c.POINTER(w.DWORD)]
def verify_token(pid):
    proc = k.OpenProcess(0x1000|0x100000,False,pid)
    if not proc: raise c.WinError(c.get_last_error())
    token=w.HANDLE()
    if not a.OpenProcessToken(proc,8,c.byref(token)): raise c.WinError(c.get_last_error())
    try:
        for cls,expected in [(29,1),(30,0)]: # TokenIsAppContainer, TokenCapabilities.GroupCount
            buf=c.create_string_buffer(4096); length=w.DWORD()
            if not a.GetTokenInformation(token,cls,buf,len(buf),c.byref(length)): raise c.WinError(c.get_last_error())
            assert w.DWORD.from_buffer(buf).value==expected,(cls,w.DWORD.from_buffer(buf).value)
    finally: k.CloseHandle(token)
    return proc

source=r'''
import {readFileSync,writeFileSync} from 'node:fs';
import {join,dirname} from 'node:path';
import {fileURLToPath} from 'node:url';
import {connect} from 'node:net';
import {spawnSync} from 'node:child_process';
const dir=dirname(fileURLToPath(import.meta.url));
function refused(f){try { f();return false; } catch(e) {return ['ERR_ACCESS_DENIED','EACCES','EPERM','ENOENT'].includes(e.code);}}
function connectParent(){return new Promise((resolve)=>{const s=connect(__PORT__,'127.0.0.1'); s.once('connect',()=>{s.destroy();resolve('connected')});s.once('error',e=>resolve(e.code));s.setTimeout(3000,()=>{s.destroy();resolve('timeout')});});}
const create = site => ({config(){},auth:{async loader(){return {}}},provider:{async models(){return {
  site,pid:process.pid,version:process.version,manifest:JSON.parse(readFileSync(join(dir,'package.json'),'utf8')).version,
  outside:refused(()=>readFileSync(__MARKER__)),extra:refused(()=>readFileSync(join(dir,'secret.txt'))),
  write:refused(()=>writeFileSync(join(dir,'out.txt'),'no')),
  child:refused(()=>spawnSync(process.execPath,['--version'])),
  clean: !process.env.QA_SECRET && !process.env.NODE_OPTIONS,blocked:await connectParent(),
  perms:process.permission.has('fs.write')||process.permission.has('child')||process.permission.has('addons')
}}}});
export const QoderAuthPlugin=()=>create('qoder');
export const QoderCNAuthPlugin=()=>create('qoder-cn');
'''
name='@magpie-community/opencode-qoder-auth'
with closing(socket.socket()) as server, tempfile.TemporaryDirectory(prefix='model QA ') as tmp:
    server.bind(('127.0.0.1',0)); server.listen(4); server.settimeout(0.2)
    with socket.create_connection(server.getsockname(),timeout=2): server.accept()[0].close()
    root=Path(tmp); pkg=root/'fixture 插件';pkg.mkdir(); marker=root/'marker.txt'; marker.write_text('outside')
    (pkg/'secret.txt').write_text('outside allowlist')
    (pkg/'package.json').write_text(json.dumps({'name':name,'version':'0.2.109','main':'./opencode.mjs','type':'module'}))
    (pkg/'opencode.mjs').write_text('export * from "./index.mjs";')
    (pkg/'index.mjs').write_text(source.replace('__PORT__',str(server.getsockname()[1])).replace('__MARKER__',json.dumps(str(marker))),encoding='utf8')
    (pkg/'LICENSE-CLIProxyAPI').write_text('fixture')
    env={'TEMP':tmp,'TMP':tmp,'SystemRoot':os.environ['SystemRoot'],'QA_SECRET':'not-a-real-secret'}
    for name in os.environ.get('QA_EXTRA','').split(','):
        if name in ('LOCALAPPDATA','APPDATA','USERPROFILE','windir','SystemDrive','ProgramData','ProgramFiles'): env[name]=os.environ[name]
    def args(site):return [str(helper),str(node),str(host),str(pkg),'0.2.109',site]
    bad=subprocess.run(args('unknown-site'),input=b'',capture_output=True,env=env,timeout=12)
    assert bad.returncode!=0 and not bad.stdout, 'bad site was not rejected'
    print('rejected invalid site')
    rejected=subprocess.run(args('qoder'),input=b'',capture_output=True,env=env,timeout=12)
    assert rejected.returncode!=0 and b'layout' in rejected.stderr, rejected.stderr
    (pkg/'secret.txt').rename(root/'unapproved.txt')
    print('rejected unexpected package file')
    for site in ('qoder','qoder-cn'):
        p=subprocess.Popen(args(site),env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        proc=None
        timeout=threading.Timer(18,p.kill);timeout.start()
        try:
            def send(frame):
                p.stdin.write((json.dumps(frame)+'\n').encode());p.stdin.flush();
                line=p.stdout.readline(16384)
                if not line: raise RuntimeError('empty stdout')
                return json.loads(line)
            hello=send(dict(type='hello',id='h1',site=site,protocol='baocode-model-plugin',protocolVersion=1,account='',maxFrameBytes=1024*1024))
            assert hello['type']=='ready',hello
            reply=send(dict(type='models',id='r1')); assert reply['type']=='result',reply
            value=reply['value'];print(site,value)
            assert value['site']==site and value['version']=='v24.24.0' and value['manifest']=='0.2.109'
            assert all(value[key] for key in ('outside','extra','write','child','clean')) and not value['perms']
            assert value['blocked'] in ('EACCES','EPERM','ENETUNREACH','ECONNREFUSED','ETIMEDOUT'),value['blocked']
            try: server.accept();raise AssertionError('connected to host')
            except socket.timeout: pass
            proc=verify_token(value['pid']);print('AppContainer, zero capabilities')
            if site=='qoder':
                p.stdin.write(b'{"type":"shutdown"}\n');p.stdin.flush()
            p.stdin.close();assert p.wait(8)==0
            assert k.WaitForSingleObject(proc,5000)==0,'Node survived helper'
            print('reaped')
        except Exception:
            if p.poll() is None and not p.stdin.closed: p.stdin.close()
            p.wait(8);print('exit',p.returncode,p.stderr.read(600));raise
        finally:
            timeout.cancel()
            if proc:k.CloseHandle(proc)
