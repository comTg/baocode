"""Offline Windows preflight, fixed known versions only; no account or chat."""
import sys, os, json, hashlib, subprocess, tempfile, tarfile, threading
from pathlib import Path
assert sys.flags.isolated
base=Path(__file__).resolve().parent.parent
wt=base.parent/'baocode-model-plugin-windows-isolation'
helper=Path(sys.argv[1]).resolve(strict=True)
node=base/'artifacts/windows-test.UBjBm4Ul/x64/checked-mFhXGC/node.exe'
host=wt/'assets/model_plugins/host.mjs'
assert hashlib.sha256(node.read_bytes()).hexdigest()=='48d1892809ac34d21aed7b21b3fbf6d6a4273b34a6637215e02f2d8fcefcb38e'
versions={'0.2.108':'1ff65e4eecc3f8c7ec15acea72dc5962110c02c3002971e2ae4149c915e17047e75ce1e45e9d4d687ab3e758167294a6f0909c32956c7253cf35564a1ca7ef08','0.2.109':'298f5f30ae85983880f7ac46bf8ec4e4ebd56f05046ee2f4e363d2644a43cef6309fe17266128b278d61083785fbf26c648e6e2e2d9befd2ce8549b38fe61aaf'}
profiles=Path(os.environ['LOCALAPPDATA'])/'Packages'
def profile_names(): return {p.name for p in profiles.glob('BaoCodePlugin*')}
before=profile_names()
for v,h in versions.items():
    f=base/'artifacts'/v/'plugin.tgz'
    assert hashlib.sha512(f.read_bytes()).hexdigest()==h
    with tempfile.TemporaryDirectory(prefix='offline-package-') as temp,tarfile.open(f) as archive:
        dest=Path(temp)
        for n in ['package.json','opencode.mjs','index.mjs','LICENSE-CLIProxyAPI']:
            m=archive.getmember('package/'+n);assert m.isfile() and 0<m.size<1_000_000
            with (dest/n).open('xb') as out:out.write(archive.extractfile(m).read())
        for site,n in [('qoder',17),('qoder-cn',4)]:
            with tempfile.TemporaryDirectory(prefix='host-qa-') as work:
                env={'SystemRoot':os.environ['SystemRoot'],'TEMP':work,'TMP':work}
                p=subprocess.Popen([helper,node,host,dest,v,site],cwd=work,env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
                guard=threading.Timer(22,p.kill);guard.start()
                try:
                    def send(frame):
                        p.stdin.write((json.dumps(frame)+'\n').encode());p.stdin.flush();line=p.stdout.readline(1048577);assert len(line)<1048577
                        if not line:raise RuntimeError('closed')
                        return json.loads(line)
                    hello=send(dict(type='hello',id='h1',site=site,protocol='baocode-model-plugin',protocolVersion=1,account='',maxFrameBytes=1024*1024))
                    assert hello['type']=='ready' and hello['packageVersion']==v and hello['site']==site,hello
                    r=send(dict(type='models',id='r1'));assert r['type']=='result',r['type'];assert isinstance(r['value'],dict) and len(r['value'])==n
                    p.stdin.write(b'{"type":"shutdown"}\n');p.stdin.flush()
                finally:
                    if not p.stdin.closed: p.stdin.close()
                    try: code=p.wait(10)
                    finally:guard.cancel()
                    err=p.stderr.read(400)
                    assert not code and not err,(code,err)
                assert not list(Path(work).iterdir())
                assert profile_names()==before,'profile cleanup failed'
                print(v,site,'models:',n,'no working files or profile left')
