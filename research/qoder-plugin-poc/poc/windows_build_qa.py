from pathlib import Path
import subprocess,sys,tempfile,os
assert sys.flags.isolated
root=Path(__file__).resolve().parent
out=Path(tempfile.mkdtemp(prefix='cpp-',dir=root.parent/'results'))
wt=root.parents[1]/'baocode-model-plugin-windows-isolation'
source=wt/'windows/ModelPluginSandbox/main.cpp'
s=source.read_text(encoding='utf8')
if '--child' in sys.argv:
    names=sys.argv[2].split(',')
    assert set(names)<={'LOCALAPPDATA','APPDATA','USERPROFILE','Path','SystemDrive','windir','ProgramData'}
    marker='  add_environment(L"SystemRoot", system_root);'
    assert marker in s
    s=s.replace(marker,'\n'.join([f'  add_environment(L"{n}", work_directory);' for n in names if n.lower()<'systemroot']+[marker])).replace('  add_environment(L"TMP", work_directory);','\n'.join(['  add_environment(L"TMP", work_directory);']+[f'  add_environment(L"{n}", work_directory);' for n in names if n.lower()>'tmp']))
    if '--preserve' in sys.argv:
        s=s.replace('L" --permission"','L" --permission --preserve-symlinks-main --preserve-symlinks"')
    source=out/'child.cpp';source.write_text(s,encoding='utf8')
if '--diagnose' in sys.argv:
    s=s.replace('return false;', 'do { const auto le = GetLastError(); fprintf(stderr, "test-only failure line %d, error %lu\\n", __LINE__, le);return false; } while (0);').replace('child_in.reset();','if (!created) fprintf(stderr,"CreateProcess denied %lu\\n",GetLastError()); child_in.reset();')
    source=out/'diagnostic.cpp';source.write_text(s,encoding='utf8')
bat=out/'make.cmd'
bat.write_text(r'''@echo off
set "PATH=C:\Program Files (x86)\Microsoft Visual Studio\Installer;%PATH%"
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" >nul
if errorlevel 1 exit /b 1
cl /nologo /std:c++17 /EHsc /W4 /WX /utf-8 /DUNICODE /D_UNICODE /DNOMINMAX /DWIN32_LEAN_AND_MEAN /D_WIN32_WINNT=0x0A00 /D_HAS_EXCEPTIONS=0 /D_DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR "''' + str(source) + r'''" /Fe:baocode-plugin-sandbox.exe /link advapi32.lib userenv.lib bcrypt.lib
exit /b %errorlevel%
''',encoding='ascii')
print('qa',out,flush=True)
subprocess.run(['cmd.exe','/d','/c',str(bat)],cwd=out,check=True)
host=wt/'assets/model_plugins/host.mjs'
if '--native' in sys.argv:
    js=host.read_text(encoding='utf8').replace('realpathSync(', 'realpathSync.native(')
    host=out/'host.mjs';host.write_text(js,encoding='utf8')
subprocess.run([sys.executable,'-I',str(root/'windows_host_smoke.py'),str(out/'baocode-plugin-sandbox.exe'),str(root.parent/'artifacts/windows-test.UBjBm4Ul/x64/checked-mFhXGC/node.exe'),str(host)],cwd=root,check=True)
