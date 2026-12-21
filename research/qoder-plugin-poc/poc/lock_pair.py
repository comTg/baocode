# No real accounts. Only a new directory and child processes created here.
import subprocess as sp, tempfile, selectors, pathlib, sys, time
cmd=[sys.argv[1],'--packages='+str(pathlib.Path('.dart_tool/package_config.json').absolute()),str(pathlib.Path(__file__).with_suffix('.dart'))]
children=[]
def launch(root,site,op):
    p=sp.Popen(cmd+[root,site,op], stdin=sp.PIPE,stdout=sp.PIPE,bufsize=0)
    children.append(p)
    return p
def output(p,t):
    with selectors.DefaultSelector() as s:
        s.register(p.stdout,selectors.EVENT_READ)
        if not s.select(t): return None
        return p.stdout.readline().strip()
with tempfile.TemporaryDirectory(prefix='coord-pair-') as root:
    try:
        a=launch(root,'qoder','hold'); assert output(a,10)==b'ready' and output(a,4)==b'locked'
        b=launch(root,'qoder','wait'); c=launch(root,'qoderCn','wait')
        assert output(b,10)==b'ready';assert output(c,10)==b'ready'
        assert output(c,3)==b'locked' and output(c,3)==b'done' and c.wait(3)==0
        assert output(b,0.3)==None
        a.kill(); a.wait(3)
        assert output(b,4)==b'locked' and output(b,3)==b'done' and b.wait(3)==0
        print('3 Dart processes: same site waited, other site proceeded, lock released on holder termination')
    finally:
        for p in children:
            if p.poll() is None: p.kill(); p.wait(3)
