param(
  [switch]$Check,
  [switch]$FixAutomatically
)

$ErrorActionPreference = 'Stop'
$script:ToolDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:BackupDir = Join-Path $script:ToolDir 'backup'
$script:ErrorLogPath = Join-Path $script:ToolDir 'GeminiPatchTool-error.log'

trap {
  $errMsg = ''
  try { $errMsg = [string]$_.Exception.Message } catch {}
  try {
    $logLine = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $errMsg
    if ($_.ScriptStackTrace) { $logLine += "`r`n" + $_.ScriptStackTrace }
    Add-Content -LiteralPath $script:ErrorLogPath -Value $logLine -Encoding UTF8 -ErrorAction SilentlyContinue
  } catch {}
  if (-not ($Check -or $FixAutomatically)) {
    try {
      Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
      [System.Windows.Forms.MessageBox]::Show(
        "工具启动失败：`r`n$errMsg`r`n`r`n错误日志：`r`n$($script:ErrorLogPath)",
        'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    } catch {}
  }
  exit 1
}
$script:GeminiRoot = Join-Path $env:LOCALAPPDATA 'Google\Gemini'
$script:TargetOverrideDir = $null
$script:ToolVersion = '1.0.2'
$script:UpdateCheckUrl = 'https://api.github.com/repos/AomiRaku/gemini-login-fix/releases/latest'
$script:UpdateFallbackUrl = 'https://github.com/AomiRaku/gemini-login-fix/releases/latest'
$script:UpdateMaxRetries = 3
$script:UpdateRetryCount = 0
$script:UpdateManualCheck = $false
$script:UpdateRunspace = $null
$script:UpdatePS = $null
$script:UpdateHandle = $null
$script:PatchPattern = 'enableProxyResolver:q7()'
$script:PatchedMarker = 'enableProxyResolver:true'
$script:Latin1 = [System.Text.Encoding]::GetEncoding(28591)
$script:ExeHashCache = @{}
$script:StateCacheKey = $null
$script:StateCacheValue = $null

Add-Type -TypeDefinition @"
using System;
using System.Security.Cryptography;
using System.Text;
public static class GeminiByteUtil {
  public static int Find(byte[] data, byte[] pat, int start, int end) {
    if (data == null || pat == null || pat.Length == 0) return -1;
    int n = end - pat.Length;
    for (int i = Math.Max(0, start); i <= n; i++) {
      if (data[i] != pat[0]) continue;
      int j = 1;
      while (j < pat.Length && data[i + j] == pat[j]) j++;
      if (j == pat.Length) return i;
    }
    return -1;
  }
  public static string Sha256Hex(byte[] data, int offset, int count) {
    using (var sha = SHA256.Create()) {
      var h = sha.ComputeHash(data, offset, count);
      var sb = new StringBuilder(64);
      foreach (var b in h) sb.Append(b.ToString("x2"));
      return sb.ToString();
    }
  }
}
"@

function New-TargetFromDir {
  param([string]$Dir)
  $name = Split-Path -Leaf $Dir
  $ver = $name
  if ($name -match '^app-(.+)$') { $ver = $Matches[1] }
  return @{
    Version = $ver
    DirName = $name
    Dir     = $Dir
    Asar    = Join-Path $Dir 'resources\app.asar'
    Exe     = Join-Path $Dir 'Gemini.exe'
  }
}

function Test-TargetDir {
  param([string]$Dir)
  if (-not $Dir) { return $false }
  return (Test-Path -LiteralPath (Join-Path $Dir 'resources\app.asar')) -and
         (Test-Path -LiteralPath (Join-Path $Dir 'Gemini.exe'))
}

function Get-TargetInfo {
  if ($script:TargetOverrideDir) {
    if (Test-TargetDir $script:TargetOverrideDir) {
      return (New-TargetFromDir $script:TargetOverrideDir)
    }
    $script:TargetOverrideDir = $null
  }
  if (-not (Test-Path -LiteralPath $script:GeminiRoot)) { return $null }
  $dirs = @(Get-ChildItem -LiteralPath $script:GeminiRoot -Directory -Filter 'app-*' -ErrorAction SilentlyContinue | Where-Object {
    (Test-Path -LiteralPath (Join-Path $_.FullName 'resources\app.asar')) -and
    (Test-Path -LiteralPath (Join-Path $_.FullName 'Gemini.exe'))
  })
  if ($dirs.Count -eq 0) { return $null }
  $best = $null
  $bestVer = [version]'0.0'
  foreach ($d in $dirs) {
    $v = [version]'0.0'
    try { $v = [version]$d.Name.Substring(4) } catch {}
    if (($null -eq $best) -or ($v -gt $bestVer)) { $best = $d; $bestVer = $v }
  }
  return @{
    Version = $best.Name.Substring(4)
    DirName = $best.Name
    Dir     = $best.FullName
    Asar    = Join-Path $best.FullName 'resources\app.asar'
    Exe     = Join-Path $best.FullName 'Gemini.exe'
  }
}

function Test-ExeHeaderHash {
  param($Target, [string]$HeaderHashHex)
  $fi = Get-Item -LiteralPath $Target.Exe
  $key = "$($Target.Exe)|$($fi.LastWriteTimeUtc.Ticks)|$($fi.Length)|$HeaderHashHex"
  if ($script:ExeHashCache.ContainsKey($key)) { return [bool]$script:ExeHashCache[$key] }
  $exe = [System.IO.File]::ReadAllBytes($Target.Exe)
  $pat = [System.Text.Encoding]::ASCII.GetBytes($HeaderHashHex)
  $found = ([GeminiByteUtil]::Find($exe, $pat, 0, $exe.Length) -ge 0)
  $script:ExeHashCache[$key] = $found
  return $found
}

function Get-State {
  param($Target)
  $r = @{ Code = 'unknown'; Text = '无法识别当前版本'; Color = 'Gray'; Detail = ''; MainHashOk = $false; ExeHashOk = $false; HeaderHash = '' }
  if ($null -eq $Target) {
    $r.Code = 'noinstall'; $r.Text = '未找到 Gemini 安装'; $r.Color = 'Firebrick'
    $r.Detail = "未找到 $($script:GeminiRoot)\app-*\resources\app.asar"
    return $r
  }
  $cacheKey = $null
  try {
    $ai = Get-Item -LiteralPath $Target.Asar -ErrorAction Stop
    $ei = Get-Item -LiteralPath $Target.Exe -ErrorAction Stop
    $cacheKey = "$($Target.Asar)|$($ai.Length)|$($ai.LastWriteTimeUtc.Ticks)|$($Target.Exe)|$($ei.Length)|$($ei.LastWriteTimeUtc.Ticks)"
    if (($null -ne $script:StateCacheKey) -and ($cacheKey -eq $script:StateCacheKey)) { return $script:StateCacheValue }
  } catch { $cacheKey = $null }
  try {
    $bytes = [System.IO.File]::ReadAllBytes($Target.Asar)
    if ($bytes.Length -lt 16) { throw 'app.asar 太小' }
    $headerSize = [BitConverter]::ToUInt32($bytes, 4)
    $jsonSize = [BitConverter]::ToUInt32($bytes, 12)
    if (($jsonSize -le 0) -or ((16 + $jsonSize) -gt $bytes.Length)) { throw 'app.asar 头长度异常' }
    $headerJson = [System.Text.Encoding]::UTF8.GetString($bytes, 16, $jsonSize)
    $header = $headerJson | ConvertFrom-Json
    $srcNode = $header.files.PSObject.Properties['src'].Value
    $node = $srcNode.files.PSObject.Properties['main.js'].Value
    if ($null -eq $node) { throw 'app.asar 中未找到 src/main.js' }
    $off = [int](8 + [int64]$headerSize + [int64]$node.offset)
    $size = [int]$node.size
    if (($off + $size) -gt $bytes.Length) { throw 'main.js 偏移越界' }

    $mainStr = $script:Latin1.GetString($bytes, $off, $size)
    $hash = [GeminiByteUtil]::Sha256Hex($bytes, $off, $size)
    $headerHash = [GeminiByteUtil]::Sha256Hex($bytes, 16, $jsonSize)
    $expectedMainHash = [string]$node.integrity.hash
    $mainHashOk = ($hash -eq $expectedMainHash)
    $exeHashOk = Test-ExeHeaderHash -Target $Target -HeaderHashHex $headerHash

    $hasTarget = $mainStr.Contains($script:PatchPattern)
    $hasMarker = $mainStr.Contains($script:PatchedMarker)
    $r.MainHashOk = $mainHashOk
    $r.ExeHashOk = $exeHashOk
    $r.HeaderHash = $headerHash

    if ($hasMarker -and $mainHashOk -and $exeHashOk) {
      $r.Code = 'patched'; $r.Text = '已修复 · 登录请求经过系统代理'; $r.Color = 'ForestGreen'
      $r.Detail = '可直接使用系统代理，无需 TUN 模式。'
    } elseif ($hasMarker -and (-not ($mainHashOk -and $exeHashOk))) {
      $r.Code = 'broken'; $r.Text = '需要修复 · 完整性校验未通过'; $r.Color = 'Firebrick'
      $r.Detail = "已存在修复标记，但完整性校验未通过（main.js：$mainHashOk，Gemini.exe：$exeHashOk）。请执行修复或恢复原版。"
    } elseif ($hasTarget -and $mainHashOk -and $exeHashOk) {
      $r.Code = 'unpatched'; $r.Text = '未修复 · 登录请求不经过系统代理'; $r.Color = 'DarkOrange'
      $r.Detail = "版本 $($Target.Version)：尚未修复。修复前请先退出 Gemini。"
    } elseif ($hasTarget -and $mainHashOk -and (-not $exeHashOk)) {
      $r.Code = 'broken'; $r.Text = '需要修复 · 完整性校验未通过'; $r.Color = 'Firebrick'
      $r.Detail = "app.asar 仍为原始内容，但 Gemini.exe 中的完整性信息缺失。修复时会先恢复备份，再重新应用修复。"
    } elseif ($hasTarget -and (-not $mainHashOk)) {
      $r.Code = 'broken'; $r.Text = '需要修复 · 完整性校验未通过'; $r.Color = 'Firebrick'
      $r.Detail = "main.js 与完整性记录不一致。请执行修复或恢复原版。"
    } else {
      $r.Code = 'unknown'; $r.Text = '无法识别当前版本Gemini · 版本结构可能已变化（Gemini 过旧或新版未适配，请检查工具和Gemini更新。若都为最新请联系开发者适配。）'; $r.Color = 'DimGray'
      $r.Detail = "未在 $($Target.DirName) 的 main.js 中找到受支持的配置项。Gemini 可能已更新代码结构。"
    }
    if ($cacheKey) { $script:StateCacheKey = $cacheKey; $script:StateCacheValue = $r }
  } catch {
    $r.Code = 'error'; $r.Text = '无法读取应用信息'; $r.Color = 'Firebrick'
    $r.Detail = $_.Exception.Message
  }
  return $r
}

function Test-GeminiRunning {
  return [bool](Get-Process -Name 'Gemini' -ErrorAction SilentlyContinue)
}

function Ensure-GeminiClosed {
  if (-not (Test-GeminiRunning)) { return $true }
  $ans = [System.Windows.Forms.MessageBox]::Show(
    "Gemini 正在运行。`r`n`r`n继续操作前，请先完全退出 Gemini（包括后台进程）。`r`n`r`n是否现在退出 Gemini？",
    'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
  if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return $false }
  Get-Process -Name 'Gemini' -ErrorAction SilentlyContinue | ForEach-Object { try { $_.CloseMainWindow() | Out-Null } catch {} }
  Start-Sleep -Milliseconds 900
  Get-Process -Name 'Gemini' -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Kill() } catch {} }
  Start-Sleep -Milliseconds 900
  return (-not (Test-GeminiRunning))
}

function Get-BackupPaths {
  param($Target)
  return @{
    Asar = Join-Path $script:BackupDir ($Target.DirName + '.app.asar.orig')
    Exe  = Join-Path $script:BackupDir ($Target.DirName + '.Gemini.exe.orig')
  }
}

function Backup-IfMissing {
  param($Target)
  New-Item -ItemType Directory -Force -Path $script:BackupDir | Out-Null
  $b = Get-BackupPaths $Target
  if (-not (Test-Path -LiteralPath $b.Asar)) { Copy-Item -LiteralPath $Target.Asar -Destination $b.Asar -Force }
  if (-not (Test-Path -LiteralPath $b.Exe)) { Copy-Item -LiteralPath $Target.Exe -Destination $b.Exe -Force }
}

function Restore-FromBackup {
  param($Target)
  $b = Get-BackupPaths $Target
  if (-not ((Test-Path -LiteralPath $b.Asar) -and (Test-Path -LiteralPath $b.Exe))) { return $false }
  Copy-Item -LiteralPath $b.Asar -Destination $Target.Asar -Force
  Copy-Item -LiteralPath $b.Exe -Destination $Target.Exe -Force
  return $true
}

function Remove-StaleBackups {
  if (-not (Test-Path -LiteralPath $script:BackupDir)) { return }
  $existing = @{}
  if (Test-Path -LiteralPath $script:GeminiRoot) {
    Get-ChildItem -LiteralPath $script:GeminiRoot -Directory -Filter 'app-*' -ErrorAction SilentlyContinue | ForEach-Object { $existing[$_.Name] = $true }
  }
  if ($script:TargetOverrideDir) {
    $existing[(Split-Path -Leaf $script:TargetOverrideDir)] = $true
  }
  Get-ChildItem -LiteralPath $script:BackupDir -File -ErrorAction SilentlyContinue | ForEach-Object {
    if ($_.Name -match '^(app-.+?)\.(app\.asar|Gemini\.exe)\.orig$') {
      if (-not $existing.ContainsKey($Matches[1])) {
        Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
      }
    }
  }
}

function Invoke-Fix {
  param($Target)
  $state = Get-State $Target
  if ($state.Code -eq 'patched') { return @{ Ok = $true; Message = '当前已处于修复状态，无需再次操作。' } }
  if (($state.Code -eq 'unknown') -or ($state.Code -eq 'noinstall') -or ($state.Code -eq 'error')) {
    return @{ Ok = $false; Message = "无法完成修复：$($state.Text)`r`n$($state.Detail)" }
  }

  $b = Get-BackupPaths $Target
  if ($state.Code -eq 'broken') {
    if (-not (Restore-FromBackup $Target)) {
      return @{ Ok = $false; Message = '文件状态异常，且没有可用备份。请重新安装 Gemini 后再试。' }
    }
    $state = Get-State $Target
    if ($state.Code -ne 'unpatched') { return @{ Ok = $false; Message = '恢复备份后状态仍异常，无法继续。' } }
  }

  Remove-StaleBackups
  Backup-IfMissing $Target

  $bytes = [System.IO.File]::ReadAllBytes($Target.Asar)
  $headerSize = [BitConverter]::ToUInt32($bytes, 4)
  $jsonSize = [BitConverter]::ToUInt32($bytes, 12)
  $headerJson = [System.Text.Encoding]::UTF8.GetString($bytes, 16, $jsonSize)
  $header = $headerJson | ConvertFrom-Json
  $node = $header.files.PSObject.Properties['src'].Value.files.PSObject.Properties['main.js'].Value
  $off = [int](8 + [int64]$headerSize + [int64]$node.offset)
  $size = [int]$node.size
  $mainStr = $script:Latin1.GetString($bytes, $off, $size)
  $idx = $mainStr.IndexOf($script:PatchPattern)
  if ($idx -lt 0) { return @{ Ok = $false; Message = '无法完成修复：未找到所需配置项。' } }
  if ($mainStr.IndexOf($script:PatchPattern, $idx + 1) -ge 0) { return @{ Ok = $false; Message = '无法完成修复：匹配到多个配置项。' } }

  $oldMainHash = [GeminiByteUtil]::Sha256Hex($bytes, $off, $size)
  if ($oldMainHash -ne [string]$node.integrity.hash) { return @{ Ok = $false; Message = '无法完成修复：完整性校验未通过。' } }
  $oldHeaderHash = [GeminiByteUtil]::Sha256Hex($bytes, 16, $jsonSize)

  $patBytes = [System.Text.Encoding]::ASCII.GetBytes($script:PatchPattern)
  $repBytes = [System.Text.Encoding]::ASCII.GetBytes($script:PatchedMarker)
  if ($patBytes.Length -ne $repBytes.Length) { return @{ Ok = $false; Message = '无法完成修复：补丁长度不匹配。' } }

  $out = [byte[]]$bytes.Clone()
  [Array]::Copy($repBytes, 0, $out, $off + $idx, $repBytes.Length)
  $newMainHash = [GeminiByteUtil]::Sha256Hex($out, $off, $size)

  $headerLatin = $script:Latin1.GetString($bytes, 16, $jsonSize)
  $hashCount = ($headerLatin.Split([string[]]@($oldMainHash), [System.StringSplitOptions]::None)).Length - 1
  if ($hashCount -lt 1) { return @{ Ok = $false; Message = '无法完成修复：缺少完整性信息。' } }
  $newHeaderLatin = $headerLatin.Replace($oldMainHash, $newMainHash)
  if ($newHeaderLatin.Length -ne $headerLatin.Length) { return @{ Ok = $false; Message = '无法完成修复：文件头信息已变化。' } }
  $newHeaderBytes = $script:Latin1.GetBytes($newHeaderLatin)
  [Array]::Copy($newHeaderBytes, 0, $out, 16, $newHeaderBytes.Length)
  $newHeaderHash = [GeminiByteUtil]::Sha256Hex($out, 16, $jsonSize)

  $exeBytes = [System.IO.File]::ReadAllBytes($Target.Exe)
  $oldHeaderAscii = [System.Text.Encoding]::ASCII.GetBytes($oldHeaderHash)
  $newHeaderAscii = [System.Text.Encoding]::ASCII.GetBytes($newHeaderHash)
  $pos = 0
  $replaceCount = 0
  $newExe = [byte[]]$exeBytes.Clone()
  while ($true) {
    $p = [GeminiByteUtil]::Find($newExe, $oldHeaderAscii, $pos, $newExe.Length)
    if ($p -lt 0) { break }
    [Array]::Copy($newHeaderAscii, 0, $newExe, $p, $newHeaderAscii.Length)
    $pos = $p + $newHeaderAscii.Length
    $replaceCount++
  }
  if ($replaceCount -lt 1) { return @{ Ok = $false; Message = '无法完成修复：未找到应用完整性信息。' } }

  $asarTmp = $Target.Asar + '.gptool.tmp'
  $exeTmp = $Target.Exe + '.gptool.tmp'
  try {
    [System.IO.File]::WriteAllBytes($asarTmp, $out)
    [System.IO.File]::WriteAllBytes($exeTmp, $newExe)
    Move-Item -LiteralPath $asarTmp -Destination $Target.Asar -Force
    Move-Item -LiteralPath $exeTmp -Destination $Target.Exe -Force
  } catch {
    try { Restore-FromBackup $Target | Out-Null } catch {}
    try { Remove-Item -LiteralPath $asarTmp -Force -ErrorAction SilentlyContinue } catch {}
    try { Remove-Item -LiteralPath $exeTmp -Force -ErrorAction SilentlyContinue } catch {}
    return @{ Ok = $false; Message = "写入失败，已尝试恢复原始文件：$($_.Exception.Message)" }
  }

  $verify = Get-State $Target
  if ($verify.Code -eq 'patched') {
    return @{ Ok = $true; Message = "修复已完成。`r`n`r`n请重新打开 Gemini。直接使用系统代理即可，无需 TUN 模式。`r`n`r`n原文件已备份至：$($script:BackupDir)" }
  }
  Restore-FromBackup $Target | Out-Null
  return @{ Ok = $false; Message = "修复后校验未通过，已恢复原始文件：$($verify.Detail)" }
}

function Invoke-Restore {
  param($Target)
  if ($null -eq $Target) { return @{ Ok = $false; Message = '未找到 Gemini 安装。' } }
  $b = Get-BackupPaths $Target
  if (-not ((Test-Path -LiteralPath $b.Asar) -and (Test-Path -LiteralPath $b.Exe))) {
    return @{ Ok = $false; Message = "未找到版本 $($Target.DirName) 的原始文件备份。" }
  }
  Copy-Item -LiteralPath $b.Asar -Destination $Target.Asar -Force
  Copy-Item -LiteralPath $b.Exe -Destination $Target.Exe -Force
  $st = Get-State $Target
  if ($st.Code -eq 'unpatched') { return @{ Ok = $true; Message = '已恢复原版。重新打开 Gemini 即可。' } }
  return @{ Ok = $false; Message = "恢复后校验未通过：$($st.Text)。请尝试重新安装 Gemini。" }
}

function Get-SystemProxyText {
  try {
    $reg = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    if (($null -ne $reg) -and ($reg.ProxyEnable -eq 1) -and $reg.ProxyServer) {
      return "系统代理：已开启（$($reg.ProxyServer)）"
    }
    return '系统代理：未开启'
  } catch {
    return '系统代理：无法读取'
  }
}

if ($Check) {
  $t = Get-TargetInfo
  $s = Get-State $t
  if ($null -eq $t) {
    Write-Output "TARGET=none"
    Write-Output "STATE=noinstall"
    Write-Output "TEXT=$($s.Text)"
    exit 2
  }
  Write-Output "TARGET=$($t.Dir)"
  Write-Output "STATE=$($s.Code)"
  Write-Output "TEXT=$($s.Text)"
  Write-Output "DETAIL=$($s.Detail)"
  if ($s.Code -eq 'patched') { exit 0 }
  if ($s.Code -eq 'unpatched') { exit 1 }
  exit 3
}

if ($FixAutomatically) {
  if (Test-GeminiRunning) {
    Write-Output 'Gemini 正在运行。请先退出 Gemini，再执行修复。'
    exit 1
  }
  $t = Get-TargetInfo
  $r = Invoke-Fix $t
  Write-Output $r.Message
  if ($r.Ok) { exit 0 } else { exit 1 }
}

$script:InstanceMutex = $null
$mutexCreated = $false
try {
  $script:InstanceMutex = New-Object System.Threading.Mutex($true, 'Local\GeminiLoginFixTool_GUI', [ref]$mutexCreated)
} catch {
  $mutexCreated = $true
}
if (-not $mutexCreated) {
  try {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class GeminiWindowUtil {
  public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);
  [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int x, int y, int cx, int cy, uint uFlags);
  [DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
  public static IntPtr FindByTitlePrefix(string prefix) {
    IntPtr found = IntPtr.Zero;
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      if (!IsWindowVisible(h)) return true;
      StringBuilder sb = new StringBuilder(512);
      if (GetWindowText(h, sb, sb.Capacity) > 0 && sb.ToString().StartsWith(prefix, StringComparison.Ordinal)) {
        found = h;
        return false;
      }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  public static bool Activate(IntPtr hWnd) {
    if (hWnd == IntPtr.Zero) return false;
    if (IsIconic(hWnd)) ShowWindowAsync(hWnd, 9);
    else ShowWindowAsync(hWnd, 5);
    IntPtr fg = GetForegroundWindow();
    uint fgPid;
    uint fgThread = fg != IntPtr.Zero ? GetWindowThreadProcessId(fg, out fgPid) : 0;
    uint targetPid;
    uint targetThread = GetWindowThreadProcessId(hWnd, out targetPid);
    uint currentThread = GetCurrentThreadId();
    bool attachedFg = false;
    bool attachedTarget = false;
    if (fgThread != 0 && fgThread != currentThread) attachedFg = AttachThreadInput(currentThread, fgThread, true);
    if (targetThread != 0 && targetThread != currentThread && targetThread != fgThread) attachedTarget = AttachThreadInput(currentThread, targetThread, true);
    try {
      keybd_event(0x12, 0, 0, UIntPtr.Zero);
      keybd_event(0x12, 0, 2, UIntPtr.Zero);
      BringWindowToTop(hWnd);
      SetWindowPos(hWnd, new IntPtr(-1), 0, 0, 0, 0, 0x0003);
      SetWindowPos(hWnd, new IntPtr(-2), 0, 0, 0, 0, 0x0003);
      SetForegroundWindow(hWnd);
    } finally {
      if (attachedTarget) AttachThreadInput(currentThread, targetThread, false);
      if (attachedFg) AttachThreadInput(currentThread, fgThread, false);
    }
    return GetForegroundWindow() == hWnd;
  }
}
"@
    $existing = [GeminiWindowUtil]::FindByTitlePrefix('Gemini 登录修复 v')
    if ($existing -ne [IntPtr]::Zero) { [void][GeminiWindowUtil]::Activate($existing) }
  } catch {}
  exit 0
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
try { [System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false) } catch {}
[System.Windows.Forms.Application]::EnableVisualStyles()

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class GeminiDpiUtil {
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern uint GetDpiForSystem();
}
"@
$script:Dpi = 96
try {
  [void][GeminiDpiUtil]::SetProcessDPIAware()
  try {
    $d = [GeminiDpiUtil]::GetDpiForSystem()
    if ($d -ge 96) { $script:Dpi = [int]$d }
  } catch {
    try {
      $rd = [int](Get-ItemProperty -Path 'HKCU:\Control Panel\Desktop\WindowMetrics' -ErrorAction Stop).AppliedDPI
      if ($rd -ge 96) { $script:Dpi = $rd }
    } catch {}
  }
} catch {}
$script:Scale = [double]$script:Dpi / 96.0
function S {
  param([double]$v)
  return [int][Math]::Round($v * $script:Scale)
}
function New-Pt {
  param([double]$x, [double]$y)
  return (New-Object System.Drawing.Point((S $x), (S $y)))
}
function New-Sz {
  param([double]$w, [double]$h)
  return (New-Object System.Drawing.Size((S $w), (S $h)))
}

$form = New-Object System.Windows.Forms.Form
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
$form.Text = "Gemini 登录修复 v$($script:ToolVersion)"
$form.StartPosition = 'CenterScreen'
$form.ClientSize = New-Pt 560 386
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

$title = New-Object System.Windows.Forms.Label
$title.Text = "Gemini Desktop 登录修复 v$($script:ToolVersion)"
$title.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 12, [System.Drawing.FontStyle]::Bold)
$title.AutoSize = $true
$title.Location = New-Pt 20 15
$form.Controls.Add($title)

$lblVersion = New-Object System.Windows.Forms.Label
$lblVersion.AutoSize = $true
$lblVersion.Location = New-Pt 22 52
$form.Controls.Add($lblVersion)

$lblProxy = New-Object System.Windows.Forms.Label
$lblProxy.AutoSize = $true
$lblProxy.Location = New-Pt 22 74
$form.Controls.Add($lblProxy)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Location = New-Pt 20 108
$lblStatus.Size = New-Sz 520 46
$lblStatus.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 11, [System.Drawing.FontStyle]::Bold)
$form.Controls.Add($lblStatus)

$txtDetail = New-Object System.Windows.Forms.TextBox
$txtDetail.Location = New-Pt 22 158
$txtDetail.Size = New-Sz 516 78
$txtDetail.Multiline = $true
$txtDetail.ReadOnly = $true
$txtDetail.BackColor = [System.Drawing.Color]::White
$txtDetail.ScrollBars = 'Vertical'
$form.Controls.Add($txtDetail)

$btnFix = New-Object System.Windows.Forms.Button
$btnFix.Text = '修复'
$btnFix.Location = New-Pt 22 254
$btnFix.Size = New-Sz 120 36
$form.Controls.Add($btnFix)

$btnRestore = New-Object System.Windows.Forms.Button
$btnRestore.Text = '恢复原版'
$btnRestore.Location = New-Pt 154 254
$btnRestore.Size = New-Sz 110 36
$form.Controls.Add($btnRestore)

$lblLastCheck = New-Object System.Windows.Forms.Label
$lblLastCheck.AutoSize = $false
$lblLastCheck.Location = New-Pt 266 264
$lblLastCheck.Size = New-Sz 152 22
$lblLastCheck.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8)
$lblLastCheck.ForeColor = [System.Drawing.Color]::DimGray
$lblLastCheck.TextAlign = 'MiddleLeft'
$lblLastCheck.Text = '最近检测：--:--:--'
$form.Controls.Add($lblLastCheck)

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = '重新检测'
$btnRefresh.Location = New-Pt 428 254
$btnRefresh.Size = New-Sz 110 36
$form.Controls.Add($btnRefresh)

$lblNote = New-Object System.Windows.Forms.Label
$lblNote.AutoSize = $false
$lblNote.Location = New-Pt 22 302
$lblNote.Size = New-Sz 516 46
$lblNote.ForeColor = [System.Drawing.Color]::DimGray
$lblNote.Text = '使登录请求经过系统代理，并同步更新完整性校验。Gemini 更新后需重新修复。'
$form.Controls.Add($lblNote)

$linkRepo = New-Object System.Windows.Forms.LinkLabel
$linkRepo.Text = '仓库链接：https://github.com/AomiRaku/gemini-login-fix'
$linkRepo.Location = New-Pt 22 354
$linkRepo.Size = New-Sz 516 22
$linkRepo.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8)
$linkRepo.LinkColor = [System.Drawing.Color]::FromArgb(0, 102, 204)
$linkRepo.ActiveLinkColor = [System.Drawing.Color]::FromArgb(0, 80, 160)
$linkRepo.Add_LinkClicked({ try { Start-Process 'https://github.com/AomiRaku/gemini-login-fix' } catch {} })
$form.Controls.Add($linkRepo)

$linkUpdate = New-Object System.Windows.Forms.LinkLabel
$linkUpdate.Text = '检查更新'
$linkUpdate.Location = New-Pt 440 18
$linkUpdate.Size = New-Sz 100 22
$linkUpdate.TextAlign = 'MiddleRight'
$linkUpdate.LinkColor = [System.Drawing.Color]::FromArgb(0, 102, 204)
$linkUpdate.ActiveLinkColor = [System.Drawing.Color]::FromArgb(0, 80, 160)
$linkUpdate.DisabledLinkColor = [System.Drawing.Color]::Gray
$form.Controls.Add($linkUpdate)

$script:CurrentTarget = $null
$script:CurrentState = $null
$script:Busy = $false
$script:InitialDetectionDone = $false
$script:LastLoggedCode = $null
$script:SessionLog = New-Object System.Collections.Generic.List[string]

function Add-Log {
  param([string]$Message)
  $clean = ($Message -replace '\s+', ' ').Trim()
  $line = '[' + (Get-Date -Format 'HH:mm:ss') + '] ' + $clean
  $script:SessionLog.Add($line)
  if ($script:SessionLog.Count -gt 500) { $script:SessionLog.RemoveAt(0) }
  $txtDetail.Text = ($script:SessionLog -join "`r`n")
  $txtDetail.SelectionStart = $txtDetail.TextLength
  $txtDetail.ScrollToCaret()
}

function Update-Ui {
  param([switch]$Force, [string]$LogAction = '')
  if ((-not $script:InitialDetectionDone) -and (-not $Force)) { return }
  if ($script:Busy -and (-not $Force)) { return }
  if ($Force) {
    $script:ExeHashCache.Clear()
    $script:StateCacheKey = $null
    $script:StateCacheValue = $null
  }
  $t = Get-TargetInfo
  $s = Get-State $t
  $script:CurrentTarget = $t
  $script:CurrentState = $s
  $lblLastCheck.Text = '最近检测：' + (Get-Date -Format 'HH:mm:ss')
  $stateCode = $(if ($null -eq $t) { 'noinstall' } else { $s.Code })
  if ($LogAction) {
    Add-Log "$LogAction：$($s.Text)"
  } elseif ($stateCode -ne $script:LastLoggedCode) {
    if ($null -eq $script:LastLoggedCode) { Add-Log "启动检测：$($s.Text)" }
    else { Add-Log "状态变更：$($s.Text)" }
  }
  $script:LastLoggedCode = $stateCode
  if ($null -eq $t) {
    $lblVersion.Text = 'Gemini 版本：未找到 Gemini'
    $lblProxy.Text = Get-SystemProxyText
    $lblStatus.Text = $s.Text
    $lblStatus.ForeColor = [System.Drawing.Color]::Firebrick
    $btnFix.Enabled = $false
    $btnRestore.Enabled = $false
    return
  }
  $lblVersion.Text = "Gemini 版本：$($t.DirName)"
  $lblProxy.Text = Get-SystemProxyText
  $lblStatus.Text = $s.Text
  try { $lblStatus.ForeColor = [System.Drawing.Color]::FromName($s.Color) } catch { $lblStatus.ForeColor = [System.Drawing.Color]::Black }

  $b = Get-BackupPaths $t
  $hasBackup = (Test-Path -LiteralPath $b.Asar) -and (Test-Path -LiteralPath $b.Exe)
  $btnFix.Enabled = ($s.Code -eq 'unpatched') -or ($s.Code -eq 'broken')
  $btnRestore.Enabled = $hasBackup -and (($s.Code -eq 'patched') -or ($s.Code -eq 'broken'))
}

function Select-GeminiTarget {
  $dlg = New-Object System.Windows.Forms.OpenFileDialog
  $dlg.Title = '请手动查找到Gemini.exe'
  $dlg.Filter = 'Gemini.exe|Gemini.exe|可执行文件 (*.exe)|*.exe'
  $dlg.CheckFileExists = $true
  $dlg.Multiselect = $false
  if (Test-Path -LiteralPath $script:GeminiRoot) { $dlg.InitialDirectory = $script:GeminiRoot }
  while ($true) {
    if ($dlg.ShowDialog($form) -ne [System.Windows.Forms.DialogResult]::OK) { return $false }
    $exe = $dlg.FileName
    $dir = Split-Path -Parent $exe
    if (((Split-Path -Leaf $exe) -ieq 'Gemini.exe') -and (Test-TargetDir $dir)) {
      $script:TargetOverrideDir = $dir
      return $true
    }
    [System.Windows.Forms.MessageBox]::Show(
      "所选文件不是有效的 Gemini 安装：`r`n$exe`r`n`r`n请选择 Gemini 程序目录中的 Gemini.exe（同目录下应存在 resources\app.asar）。",
      'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
  }
}

function Prompt-ManualTarget {
  if ($script:Busy) { return }
  if (($null -eq $script:CurrentState) -or ($script:CurrentState.Code -ne 'noinstall')) { return }
  $script:Busy = $true
  try {
    Add-Log '请手动查找 Gemini.exe'
    if (Select-GeminiTarget) {
      $script:LastLoggedCode = $null
      Update-Ui -Force -LogAction "已选择安装位置（$(Split-Path -Leaf $script:TargetOverrideDir)）"
    } else {
      Add-Log '已取消手动选择'
    }
  } catch {
    Add-Log "无法选择安装位置：$($_.Exception.Message)"
  } finally {
    $script:Busy = $false
  }
}

$btnFix.Add_Click({
  if ($script:Busy) { return }
  try {
    if (-not (Ensure-GeminiClosed)) { Add-Log '已取消修复：Gemini 仍在运行'; return }
    $fresh = Get-TargetInfo
    if ($null -eq $fresh) { Add-Log '无法修复：未找到 Gemini 安装'; return }
    $script:CurrentTarget = $fresh
    Add-Log "开始修复（版本 $($fresh.DirName)）"
    $script:Busy = $true
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    [System.Windows.Forms.Application]::DoEvents()
    $r = Invoke-Fix $script:CurrentTarget
    $script:Busy = $false
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
    if ($r.Ok) { Add-Log '修复完成' } else { Add-Log "修复未完成：$($r.Message)" }
    Update-Ui -Force
    [System.Windows.Forms.MessageBox]::Show($r.Message, 'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::OK, $(if ($r.Ok) { [System.Windows.Forms.MessageBoxIcon]::Information } else { [System.Windows.Forms.MessageBoxIcon]::Error })) | Out-Null
    if ($r.Ok) {
      $exe = Join-Path $script:GeminiRoot 'Gemini.exe'
      if (-not (Test-Path -LiteralPath $exe)) { $exe = $fresh.Exe }
      if (Test-Path -LiteralPath $exe) {
        $ans = [System.Windows.Forms.MessageBox]::Show('是否立即打开 Gemini？', 'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) { Start-Process -FilePath $exe; Add-Log '已打开 Gemini' }
      }
    }
  } catch {
    $script:Busy = $false
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
    Add-Log "操作未完成：$($_.Exception.Message)"
    [System.Windows.Forms.MessageBox]::Show("操作未完成：$($_.Exception.Message)", 'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
  }
})

$btnRestore.Add_Click({
  if ($script:Busy) { return }
  try {
    $ans = [System.Windows.Forms.MessageBox]::Show('确定要恢复 Gemini 的原始文件吗？', 'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }
    if (-not (Ensure-GeminiClosed)) { Add-Log '已取消恢复：Gemini 仍在运行'; return }
    $fresh = Get-TargetInfo
    if ($null -eq $fresh) { Add-Log '无法恢复原版：未找到 Gemini 安装'; return }
    $script:CurrentTarget = $fresh
    Add-Log "开始恢复原版（版本 $($fresh.DirName)）"
    $script:Busy = $true
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    [System.Windows.Forms.Application]::DoEvents()
    $r = Invoke-Restore $script:CurrentTarget
    $script:Busy = $false
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
    if ($r.Ok) { Add-Log '已恢复原版' } else { Add-Log "恢复未完成：$($r.Message)" }
    Update-Ui -Force
    [System.Windows.Forms.MessageBox]::Show($r.Message, 'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::OK, $(if ($r.Ok) { [System.Windows.Forms.MessageBoxIcon]::Information } else { [System.Windows.Forms.MessageBoxIcon]::Error })) | Out-Null
  } catch {
    $script:Busy = $false
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
    Add-Log "操作未完成：$($_.Exception.Message)"
    [System.Windows.Forms.MessageBox]::Show("操作未完成：$($_.Exception.Message)", 'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
  }
})

$btnRefresh.Add_Click({
  if ($script:Busy) { return }
  $script:Busy = $true
  try {
    $btnRefresh.Enabled = $false
    $btnRefresh.Text = '正在检测…'
    $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    [System.Windows.Forms.Application]::DoEvents()
    Update-Ui -Force -LogAction '重新检测'
    $lblLastCheck.Text = '已更新：' + (Get-Date -Format 'HH:mm:ss')
    $btnRefresh.Text = '已完成'
    [System.Windows.Forms.Application]::DoEvents()
    Start-Sleep -Milliseconds 700
  } catch {
    Add-Log "无法完成检测：$($_.Exception.Message)"
  } finally {
    $script:Busy = $false
    $btnRefresh.Text = '重新检测'
    $btnRefresh.Enabled = $true
    $form.Cursor = [System.Windows.Forms.Cursors]::Default
  }
  if (($null -ne $script:CurrentState) -and ($script:CurrentState.Code -eq 'noinstall')) { Prompt-ManualTarget }
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 3000
$timer.Add_Tick({ try { Update-Ui } catch {} })

$script:UpdateCheckScript = @'
param($url)
try {
  try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
  $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 10 -Headers @{ 'User-Agent' = 'GeminiPatchTool' } -ErrorAction Stop
  $obj = $resp.Content | ConvertFrom-Json -ErrorAction Stop
  return [pscustomobject]@{ Ok = $true; Tag = [string]$obj.tag_name; Url = [string]$obj.html_url; Error = '' }
} catch {
  $code = 0
  try { if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } } catch {}
  if ($code -eq 404) {
    return [pscustomobject]@{ Ok = $true; Tag = ''; Url = ''; Error = '' }
  }
  return [pscustomobject]@{ Ok = $false; Tag = ''; Url = ''; Error = $_.Exception.Message }
}
'@

function Compare-ToolVersion {
  param([string]$RemoteTag)
  if (-not $RemoteTag) { return $false }
  $v = $RemoteTag.Trim()
  if ($v -match '^[vV](.+)$') { $v = $Matches[1] }
  try {
    $remote = [version]$v
    $local = [version]$script:ToolVersion
  } catch { return $false }
  return ($remote -gt $local)
}

function Clear-UpdateCheckRun {
  if ($script:UpdatePS) { try { $script:UpdatePS.Dispose() } catch {} }
  if ($script:UpdateRunspace) {
    try { $script:UpdateRunspace.Close() } catch {}
    try { $script:UpdateRunspace.Dispose() } catch {}
  }
  $script:UpdatePS = $null
  $script:UpdateRunspace = $null
  $script:UpdateHandle = $null
}

function Show-UpdateAvailable {
  param([string]$Tag, [string]$Url)
  Add-Log "检测到工具新版本：$Tag"
  $ans = [System.Windows.Forms.MessageBox]::Show(
    "检测到工具新版本：$Tag`r`n当前版本：v$($script:ToolVersion)`r`n`r`n是否前往下载？",
    'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Information)
  if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
    if (-not $Url) { $Url = $script:UpdateFallbackUrl }
    try { Start-Process $Url } catch {}
  }
}

function Complete-UpdateCheckFailure {
  if ($script:UpdateManualCheck) {
    $script:UpdateManualCheck = $false
    $script:UpdateRetryCount = 0
    $updateRetryTimer.Stop()
    $linkUpdate.Enabled = $true
    Add-Log '检查更新失败。'
    [System.Windows.Forms.MessageBox]::Show('检查更新失败。', 'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
    return
  }
  if ($script:UpdateRetryCount -lt $script:UpdateMaxRetries) {
    $script:UpdateRetryCount++
    $updateRetryTimer.Start()
    return
  }
  $script:UpdateRetryCount = 0
  Add-Log '检查更新失败。'
  [System.Windows.Forms.MessageBox]::Show('检查更新失败。', 'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
}

function Complete-UpdateCheckAttempt {
  if ($null -eq $script:UpdateHandle) { return }
  if (-not $script:UpdateHandle.IsCompleted) { return }
  $updatePollTimer.Stop()
  $result = $null
  try { $result = @($script:UpdatePS.EndInvoke($script:UpdateHandle)) | Select-Object -First 1 } catch { $result = $null }
  Clear-UpdateCheckRun
  if (($null -ne $result) -and [bool]$result.Ok) {
    $tag = ([string]$result.Tag).Trim()
    if ($tag -and (Compare-ToolVersion $tag)) {
      Show-UpdateAvailable -Tag $tag -Url ([string]$result.Url)
    } elseif ($script:UpdateManualCheck) {
      if ($tag) {
        Add-Log '检查更新：当前已是最新版本'
        [System.Windows.Forms.MessageBox]::Show('当前已是最新版本。', 'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
      } else {
        Add-Log '检查更新：未找到可用版本'
        [System.Windows.Forms.MessageBox]::Show('未找到可用版本。', 'Gemini 登录修复', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
      }
    }
    $script:UpdateManualCheck = $false
    $linkUpdate.Enabled = $true
    return
  }
  Complete-UpdateCheckFailure
}

function Start-UpdateCheckAttempt {
  if ($null -ne $script:UpdateHandle) { return }
  try {
    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $rs.Open()
    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($script:UpdateCheckScript).AddArgument($script:UpdateCheckUrl)
    $script:UpdateRunspace = $rs
    $script:UpdatePS = $ps
    $script:UpdateHandle = $ps.BeginInvoke()
    $updatePollTimer.Start()
  } catch {
    Clear-UpdateCheckRun
    Complete-UpdateCheckFailure
  }
}

function Start-UpdateCheck {
  $script:UpdateRetryCount = 0
  $script:UpdateManualCheck = $false
  Start-UpdateCheckAttempt
}

$updatePollTimer = New-Object System.Windows.Forms.Timer
$updatePollTimer.Interval = 200
$updatePollTimer.Add_Tick({ try { Complete-UpdateCheckAttempt } catch {} })

$updateRetryTimer = New-Object System.Windows.Forms.Timer
$updateRetryTimer.Interval = 10000
$updateRetryTimer.Add_Tick({ $updateRetryTimer.Stop(); try { Start-UpdateCheckAttempt } catch {} })

$linkUpdate.Add_LinkClicked({
  if (-not $script:InitialDetectionDone) { return }
  if ($script:Busy) { return }
  if (-not $linkUpdate.Enabled) { return }
  $updateRetryTimer.Stop()
  $script:UpdateRetryCount = 0
  $script:UpdateManualCheck = $true
  $linkUpdate.Enabled = $false
  if ($null -eq $script:UpdateHandle) { Start-UpdateCheckAttempt }
})

function Invoke-StartupDetection {
  try {
    Update-Ui -Force
  } catch {
    Add-Log "启动检测异常：$($_.Exception.Message)"
  }
  $script:InitialDetectionDone = $true
  $timer.Start()
  if (($null -ne $script:CurrentState) -and ($script:CurrentState.Code -eq 'noinstall')) { Prompt-ManualTarget }
  Start-UpdateCheck
}

$startupTimer = New-Object System.Windows.Forms.Timer
$startupTimer.Interval = 80
$startupTimer.Add_Tick({
  $startupTimer.Stop()
  try { Invoke-StartupDetection } catch { Add-Log "启动检测异常：$($_.Exception.Message)" }
})

$form.Add_Shown({
  $lblVersion.Text = 'Gemini 版本：正在检测…'
  $lblProxy.Text = '系统代理：正在检测…'
  $lblStatus.Text = '正在检测…'
  $lblStatus.ForeColor = [System.Drawing.Color]::DimGray
  $btnFix.Enabled = $false
  $btnRestore.Enabled = $false
  [System.Windows.Forms.Application]::DoEvents()
  $startupTimer.Start()
})
$form.Add_Activated({ try { Update-Ui } catch {} })

[System.Windows.Forms.Application]::Run($form)
