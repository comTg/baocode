"""WSL offline smoke test. Run with python3 -I; no installation, no login."""
import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

SRC = Path(__file__).resolve().parent
ART = SRC.parent / 'artifacts'
RESULTS = SRC.parent / 'results'
DART = Path(sys.argv[1]).resolve(strict=True)
VERSIONS = {
    '0.2.108': 'H/ZeTuzD+MfsFazqctxZYhEMAsMAKXHirkFJyRXhcEfnXOHkXp1NaHqz51gWcpSm8JCcMpVsclPPNVZKHKfvCA==',
    '0.2.109': 'KY9fMK6FmDiA96xGv47E5OvVbwUEbuL042PSZEpDzvYwn+FyZhKLJ41hCDeF+/JsZI5uLi2b79LOhUmzj+Yarw==',
}
NODE_SHA = 'd804845d34eddc21dc1092b519d643ef40b1f58ec5dec5c22b1f4bd8fabde6c9'

def require(ok, message):
    if not ok:
        raise ValueError(message)

def extract(archive, names, dest, limit):
    # Only regular files with exact expected names, never permissions, paths or links.
    dest.mkdir()
    with tarfile.open(archive, 'r:*') as source:
        for name in names:
            member = source.getmember(name)
            require(member.isfile() and 0 < member.size <= limit, 'invalid member')
            with source.extractfile(member) as data, (dest/Path(name).name).open('xb') as out:
                shutil.copyfileobj(data, out)

def verify(archive, expected):
    require(hashlib.sha512(archive.read_bytes()).digest()==base64.b64decode(expected),'integrity mismatch')

def setup(root):
    archive = ART/'node-24.16.0/node.tar.xz'
    require(hashlib.sha256(archive.read_bytes()).hexdigest()==NODE_SHA,'bad Node digest')
    extract(archive,['node-v24.16.0-linux-x64/bin/node'],root/'runtime',160_000_000)
    (root/'runtime/node').chmod(0o555)
    for name in ['libc.so.6','libm.so.6','libgcc_s.so.1','libstdc++.so.6','libpthread.so.0','libdl.so.2','librt.so.1','ld-linux-x86-64.so.2']:
        src = Path('/lib/x86_64-linux-gnu')/name
        dest = root/('lib64' if name.startswith('ld-') else 'lib/x86_64-linux-gnu')/name
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dest)
        dest.chmod(0o555)
    (root/'scripts').mkdir()
    shutil.copyfile(SRC/'host.mjs',root/'scripts/host.mjs')
    for v, digest in VERSIONS.items():
        package = ART/v/'plugin.tgz'
        verify(package,digest)
        extract(package,['package/'+f for f in ['package.json','index.mjs','opencode.mjs','opencode2.mjs']],root/v,1_000_000)

def run(root,version):
    # Nothing from the project, login directories, environment or network is available inside.
    command = [str(DART),str(SRC/'bridge.dart'),version,'/usr/bin/env','-i','HOME=/empty','LANG=C.UTF-8',
        '/usr/bin/timeout','25','/usr/bin/unshare','--net','--ipc','--pid','--fork','--kill-child',
        '/usr/bin/setpriv','--no-new-privs','/usr/bin/prlimit','--cpu=12','--nofile=96',
        '/usr/sbin/chroot','--userspec=65534:65534','--groups=65534',str(root),
        '/runtime/node','--max-old-space-size=96','--permission','--allow-fs-read=/scripts',
        '--allow-fs-read=/' + version,'/scripts/host.mjs','/'+version,version]
    data = subprocess.run(command,cwd=SRC,check=True,stdout=subprocess.PIPE,text=True,timeout=35).stdout
    rows = [json.loads(line) for line in data.splitlines()]
    require([r['site'] for r in rows]==['qoder','qoder-cn'] and all(r['check']=='pass' for r in rows),'bad result')
    return rows

def main():
    require(os.getuid()==0 and sys.flags.isolated,'requires WSL root and python3 -I')
    os.umask(0o022)
    with tempfile.TemporaryDirectory(prefix='offline-qoder-',dir='/tmp') as work:
        root = Path(work)/'jail'
        root.mkdir()
        setup(root)
        state=Path(work)/'active'
        steps=[]
        for action,v in [('initial','0.2.108'),('upgrade','0.2.109'),('rollback','0.2.108')]:
            if action=='rollback':
                try:
                    verify(ART/'0.2.108/plugin.tgz',VERSIONS['0.2.109'])
                except ValueError as e:
                    require(str(e)=='integrity mismatch' and state.read_text()=='0.2.109','integrity guard')
                    steps.append({'action':'reject mismatched artifact','active':state.read_text()})
                else:
                    raise RuntimeError('bad update accepted')
            results=run(root,v)
            candidate=Path(work)/'candidate'
            candidate.write_text(v)
            candidate.replace(state)
            steps.append({'action':action,'active':state.read_text(),'checks':results})
            print(action,v,'both providers passed',flush=True)
        report={'offline':True,'realCredentials':False,'runtime':'Node 24.16.0 linux-x64','steps':steps}
        with tempfile.NamedTemporaryFile('w',prefix='verified-',suffix='.json',dir=RESULTS,delete=False) as out:
            json.dump(report,out,ensure_ascii=False,indent=2)
            print(out.name)

if __name__=='__main__':
    main()
