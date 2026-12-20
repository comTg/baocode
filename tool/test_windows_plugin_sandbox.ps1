# Offline smoke test for build\baocode-plugin-sandbox.exe with the official
# Node 24.24.0 executable (verified against the pinned SHA-256; no download, no
# external network, no accounts). It creates its own fixture host and package
# under %TEMP%, starts the helper with the fixed five arguments, and checks
# filesystem, process, environment and loopback restrictions. The only socket
# is a local loopback listener used to confirm connections are blocked, then a
# positive control confirms the listener accepts a normal connection. Run from
# PowerShell after compiling the helper:
#   powershell -NoProfile -File tool\test_windows_plugin_sandbox.ps1 -NodeExe C:\path\to\node-v24.24.0-win-x64\node.exe

param(
  [Parameter(Mandatory = $true)][string]$NodeExe,
  [string]$Helper = (Join-Path (Split-Path -Parent $PSScriptRoot) 'build\baocode-plugin-sandbox.exe')
)

$ErrorActionPreference = 'Stop'

if (-not [System.IO.Path]::IsPathRooted($NodeExe) -or
    -not (Test-Path -LiteralPath $NodeExe -PathType Leaf)) {
  throw "NodeExe must be an absolute file path: $NodeExe"
}
if (-not [System.IO.Path]::IsPathRooted($Helper) -or
    -not (Test-Path -LiteralPath $Helper -PathType Leaf)) {
  throw "Helper must be an absolute file path: $Helper"
}

$trustedNodeHashes = @{
  '48d1892809ac34d21aed7b21b3fbf6d6a4273b34a6637215e02f2d8fcefcb38e' = 'windows-x64'
  'd195496fd982b3eb399836039a4e94a110c887aa500d33ac3e4c0a4f347de096' = 'windows-arm64'
}
$nodeHash = (Get-FileHash -LiteralPath $NodeExe -Algorithm SHA256).Hash.ToLowerInvariant()
if (-not $trustedNodeHashes.ContainsKey($nodeHash)) {
  throw "NodeExe is not the pinned official Node 24.24.0 executable: $NodeExe"
}

function Quote-Arg([string]$arg) {
  if ($arg -notmatch '[\s"]') { return $arg }
  $builder = New-Object System.Text.StringBuilder
  [void]$builder.Append('"')
  $backslashes = 0
  foreach ($ch in $arg.ToCharArray()) {
    if ($ch -eq '\') {
      $backslashes++
    } elseif ($ch -eq '"') {
      [void]$builder.Append([char]'\', $backslashes * 2 + 1)
      [void]$builder.Append('"')
      $backslashes = 0
    } else {
      if ($backslashes -gt 0) {
        [void]$builder.Append([char]'\', $backslashes)
        $backslashes = 0
      }
      [void]$builder.Append($ch)
    }
  }
  if ($backslashes -gt 0) {
    [void]$builder.Append([char]'\', $backslashes * 2)
  }
  [void]$builder.Append('"')
  return $builder.ToString()
}

function Js-String([string]$value) {
  return '"' + $value.Replace('\', '\\').Replace('"', '\"') + '"'
}

$hostScript = @'
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const markerPath = __MARKER__;
const loopbackPort = __PORT__;
const pluginDir = process.argv[2];
const version = process.argv[3];
const site = process.argv[4];
const cwd = process.cwd();
const hostDir = path.dirname(fileURLToPath(import.meta.url));
const root = path.dirname(cwd);

const result = {
  argv: process.argv.slice(2),
  execPath: process.execPath,
  cwd,
  pluginDir,
  hostDir,
  envKeys: Object.keys(process.env).sort(),
  envPairs: Object.entries(process.env),
  // Windows may append the per-container application data suffix.
  localAppDataMatchesCwd:
    typeof process.env.LOCALAPPDATA === 'string' &&
    /^(?:Packages\\BaoCodePlugin[0-9a-f]{32}\\AC)?$/i.test(
      path.relative(cwd, process.env.LOCALAPPDATA),
    ),
  paths: {
    runtimeInside: path.dirname(process.execPath).toLowerCase() === path.join(root, 'runtime').toLowerCase(),
    hostInside: hostDir.toLowerCase() === path.join(root, 'host').toLowerCase(),
    pluginInside: pluginDir.toLowerCase() === path.join(root, 'plugin').toLowerCase(),
    workInside: cwd.toLowerCase() === path.join(root, 'work').toLowerCase(),
  },
  readable: {},
  denied: {},
  permissions: {
    fsWrite: process.permission ? process.permission.has('fs.write') : null,
    child: process.permission ? process.permission.has('child') : null,
    addon: process.permission ? process.permission.has('addon') : null,
  },
  checks: {},
  network: {},
  errors: [],
};

function expectDenied(name, fn) {
  try {
    fn();
    result.denied[name] = false;
  } catch (error) {
    result.denied[name] = true;
    result.denied[name + 'Code'] = String(error && (error.code || error.message));
  }
}

const blockedNetworkCodes = new Set([
  'ETIMEDOUT',
  'EACCES',
  'EPERM',
  'EHOSTUNREACH',
  'ENETUNREACH',
]);

function loopbackBlocked() {
  return new Promise((resolve) => {
    let settled = false;
    let socket = null;
    const finish = (blocked, code) => {
      if (settled) return;
      settled = true;
      clearTimeout(guard);
      if (socket) socket.destroy();
      result.checks.loopbackBlocked = blocked;
      result.network.loopbackCode = code;
      resolve();
    };
    const guard = setTimeout(() => finish(false, 'TEST_TIMEOUT'), 6000);
    try {
      socket = net.connect({ host: '127.0.0.1', port: loopbackPort });
      socket.once('connect', () => finish(false, 'CONNECTED'));
      socket.once('error', (error) => {
        const code = String(error && error.code ? error.code : 'UNKNOWN');
        finish(blockedNetworkCodes.has(code), code);
      });
    } catch (error) {
      const code = String(error && error.code ? error.code : 'UNKNOWN');
      finish(blockedNetworkCodes.has(code), code);
    }
  });
}

try {
  const sandboxRoot = path.dirname(cwd);
  result.readable.packageJson = fs.readFileSync(path.join(pluginDir, 'package.json'), 'utf8');
  result.readable.opencode = fs.readFileSync(path.join(pluginDir, 'opencode.mjs'), 'utf8');
  result.readable.index = fs.readFileSync(path.join(pluginDir, 'index.mjs'), 'utf8');
  result.readable.pluginEntries = fs.readdirSync(pluginDir).sort();
  result.checks.hostReadable = fs.readFileSync(path.join(hostDir, 'host.mjs'), 'utf8').length > 0;
  result.checks.runtimeDirEntries = (() => {
    try {
      return fs.readdirSync(path.join(sandboxRoot, 'runtime')).sort();
    } catch (error) {
      return String(error && (error.code || error.message));
    }
  })();
} catch (error) {
  result.errors.push('read fixture: ' + String(error));
}

expectDenied('writeWork', () => fs.writeFileSync(path.join(cwd, 'out.txt'), 'x'));
expectDenied('writePlugin', () => fs.writeFileSync(path.join(pluginDir, 'out.txt'), 'x'));
expectDenied('childProcess', () => spawnSync(process.execPath, ['--version']));
expectDenied('listHostDirectory', () => fs.readdirSync(hostDir));
expectDenied('readMarker', () => fs.readFileSync(markerPath, 'utf8'));
expectDenied('readLicenseNotCopied', () => fs.readFileSync(path.join(pluginDir, 'LICENSE-CLIProxyAPI'), 'utf8'));

await loopbackBlocked();
process.stdout.write(JSON.stringify(result) + '\n');
'@

$root = Join-Path ([System.IO.Path]::GetTempPath()) ('baocode-plugin-sandbox-test-' + [Guid]::NewGuid().ToString('N'))
$hostDir = Join-Path $root 'host'
$packageDir = Join-Path $root 'package'
$workDir = Join-Path $root 'work'
$secretDir = Join-Path $root 'secret'
$listener = $null
$process = $null
try {
  [void](New-Item -ItemType Directory -Path $hostDir, $packageDir, $workDir, $secretDir -Force)
  $markerPath = Join-Path $secretDir 'marker.txt'
  Set-Content -LiteralPath $markerPath -Value 'HOST_MARKER_SECRET' -NoNewline

  $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
  $listener.Start()
  $port = $listener.LocalEndpoint.Port

  Set-Content -LiteralPath (Join-Path $packageDir 'package.json') -Value '{"name":"sandbox-fixture","version":"0.0.0","marker":"pkg-json-marker"}' -NoNewline
  Set-Content -LiteralPath (Join-Path $packageDir 'opencode.mjs') -Value 'export const marker = "opencode-marker";' -NoNewline
  Set-Content -LiteralPath (Join-Path $packageDir 'index.mjs') -Value 'export const marker = "index-marker";' -NoNewline
  Set-Content -LiteralPath (Join-Path $packageDir 'LICENSE-CLIProxyAPI') -Value 'fixture license' -NoNewline

  $hostPath = Join-Path $hostDir 'host.mjs'
  $hostText = $hostScript.Replace('__MARKER__', (Js-String $markerPath)).Replace('__PORT__', [string]$port)
  Set-Content -LiteralPath $hostPath -Value $hostText -Encoding UTF8

  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $Helper
  $psi.Arguments = (@($NodeExe, $hostPath, $packageDir, '0.2.108', 'qoder-cn') | ForEach-Object { Quote-Arg $_ }) -join ' '
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.WorkingDirectory = $workDir
  $psi.EnvironmentVariables.Clear()
  $psi.EnvironmentVariables['SystemRoot'] = $env:SystemRoot
  $psi.EnvironmentVariables['TEMP'] = $workDir
  $psi.EnvironmentVariables['TMP'] = $workDir
  $psi.EnvironmentVariables['NODE_OPTIONS'] = '--require=C:\baocode-should-not-load.js'
  $psi.EnvironmentVariables['NODE_PATH'] = $secretDir
  $psi.EnvironmentVariables['BAOCODE_SANDBOX_LEAK'] = 'HOST_MARKER_SECRET'
  $psi.EnvironmentVariables['LOCALAPPDATA'] = $secretDir
  $psi.EnvironmentVariables['USERPROFILE'] = $secretDir
  $psi.EnvironmentVariables['APPDATA'] = $secretDir
  $psi.EnvironmentVariables['HOME'] = $secretDir
  $psi.EnvironmentVariables['PATH'] = $secretDir

  $process = [System.Diagnostics.Process]::Start($psi)
  $process.StandardInput.Close()
  $stdoutTask = $process.StandardOutput.ReadToEndAsync()
  $stderrTask = $process.StandardError.ReadToEndAsync()
  if (-not $process.WaitForExit(20000)) {
    try { $process.Kill() } catch {}
    throw 'Helper timed out.'
  }
  if (-not $stdoutTask.Wait(5000) -or -not $stderrTask.Wait(5000)) {
    throw 'Timed out reading helper output.'
  }
  $stdout = $stdoutTask.Result
  $stderr = $stderrTask.Result
  if ($process.ExitCode -ne 0) {
    throw "Helper exited with $($process.ExitCode): $stderr"
  }

  $lines = @($stdout -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 })
  if ($lines.Count -eq 0) { throw "No result from host. stderr: $stderr" }
  $result = $lines[-1] | ConvertFrom-Json
  $reason = "stdout: $stdout`nstderr: $stderr"
  if ($result.errors.Count -gt 0) { throw "Host errors: $($result.errors -join '; '). $reason" }

  if (($result.argv -join '|') -ne ((@($result.pluginDir, '0.2.108', 'qoder-cn')) -join '|')) {
    throw "Unexpected argv: $($result.argv -join ', ')"
  }
  if (-not $result.paths.runtimeInside -or -not $result.paths.hostInside -or
      -not $result.paths.pluginInside -or -not $result.paths.workInside) {
    throw "Sandbox copy layout mismatch: $($result.paths | ConvertTo-Json -Compress)"
  }
  $workPrefix = [System.IO.Path]::GetTempPath()
  if (-not $result.cwd.StartsWith($workPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Sandbox cwd is outside the temporary directory: $($result.cwd)"
  }
  if ([System.IO.Path]::GetFullPath($result.pluginDir) -eq [System.IO.Path]::GetFullPath($packageDir)) {
    throw 'Host read the source package instead of the isolated copy.'
  }
  $envPairs = @{}
  foreach ($pair in $result.envPairs) {
    $key = ([string]$pair[0]).ToUpperInvariant()
    $envPairs[$key] = [string]$pair[1]
  }
  foreach ($requiredEnv in @('SYSTEMROOT', 'TEMP', 'TMP', 'LOCALAPPDATA')) {
    if (-not $envPairs.ContainsKey($requiredEnv) -or
        [string]::IsNullOrWhiteSpace($envPairs[$requiredEnv])) {
      throw "Missing sandbox environment variable: $requiredEnv"
    }
  }
  $forbiddenEnv = @('NODE_OPTIONS', 'NODE_PATH', 'NODE_EXTRA_CA_CERTS', 'BAOCODE_SANDBOX_LEAK')
  foreach ($key in $forbiddenEnv) {
    if ($envPairs.ContainsKey($key)) {
      throw "Unexpected environment variable in sandbox: $key"
    }
  }
  foreach ($entry in $envPairs.GetEnumerator()) {
    $value = [string]$entry.Value
    if ($value.Contains('HOST_MARKER_SECRET') -or
        $value.IndexOf($secretDir, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
      throw "Sandbox environment leaked a parent value in $($entry.Key)"
    }
  }
  if (-not $result.localAppDataMatchesCwd) {
    throw "LOCALAPPDATA was not set to the isolated work directory: $($envPairs['LOCALAPPDATA'])"
  }
  if (-not $result.readable.packageJson.Contains('pkg-json-marker') -or
      -not $result.readable.opencode.Contains('opencode-marker') -or
      -not $result.readable.index.Contains('index-marker')) {
    throw 'Sandboxed package files did not match the fixture.'
  }
  if ((@($result.readable.pluginEntries) -join ',') -ne 'index.mjs,opencode.mjs,package.json') {
    throw "Unexpected sandbox plugin entries: $($result.readable.pluginEntries -join ', ')"
  }
  if (-not $result.checks.hostReadable) { throw 'Host script was not readable.' }
  if ($result.checks.runtimeDirEntries -is [array]) {
    throw "Runtime directory was readable despite Node permissions: $($result.checks.runtimeDirEntries -join ', ')"
  }
  if (-not $result.checks.loopbackBlocked -or
      $result.network.loopbackCode -eq 'TEST_TIMEOUT' -or
      $result.network.loopbackCode -eq 'CONNECTED') {
    throw "Loopback was not blocked: $($result.network.loopbackCode)"
  }
  if ($listener.Pending()) {
    throw 'Sandboxed host reached the loopback listener.'
  }
  $probe = $null
  $accepted = $null
  $acceptTask = $listener.AcceptTcpClientAsync()
  try {
    $probe = [System.Net.Sockets.TcpClient]::new()
    $probe.Connect([System.Net.IPAddress]::Loopback, $port)
    if (-not $acceptTask.Wait(3000)) {
      throw 'Loopback listener positive control timed out.'
    }
    $accepted = $acceptTask.Result
    if (-not $accepted.Connected) {
      throw 'Loopback listener positive control did not connect.'
    }
  } finally {
    if ($accepted -ne $null) { $accepted.Close() }
    if ($probe -ne $null) { $probe.Close() }
  }
  foreach ($name in @('writeWork', 'writePlugin', 'childProcess', 'listHostDirectory', 'readMarker', 'readLicenseNotCopied')) {
    if (-not $result.denied.$name) { throw "Denied check failed: $name" }
  }
  if ($result.permissions.fsWrite -ne $false -or $result.permissions.child -ne $false -or
      $result.permissions.addon -ne $false) {
    throw "Unexpected Node permissions: $($result.permissions | ConvertTo-Json -Compress)"
  }
  $leftover = @(Get-ChildItem -LiteralPath $workDir -Force)
  if ($leftover.Count -ne 0) {
    throw "Helper left files in its working directory: $($leftover.Name -join ', ')"
  }
  Write-Host 'Windows plugin sandbox smoke test passed.'
} finally {
  if ($process -ne $null) {
    try { if (-not $process.HasExited) { $process.Kill() } } catch {}
    try { $process.Dispose() } catch {}
  }
  if ($listener -ne $null) {
    try { $listener.Stop() } catch {}
  }
  try {
    if (Test-Path -LiteralPath $root) {
      Remove-Item -LiteralPath $root -Recurse -Force
    }
  } catch {}
}
