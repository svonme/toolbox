# 通用 Windows 前台进程管理脚本；从 PowerShell 直接调用，无需批处理入口。
# 状态文件保存在当前用户目录，按可执行文件的绝对路径隔离。
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('start', 'stop', 'status', 'restart')]
    [string]$Action,
    [Parameter(Mandatory = $true, Position = 1)]
    [string]$Executable,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ProgramArguments
)

$ErrorActionPreference = 'Stop'
if ($Action -in @('stop', 'status') -and $ProgramArguments.Count -gt 0) { throw 'stop 和 status 不接受程序参数' }
if (-not (Test-Path -LiteralPath $Executable -PathType Leaf)) { throw "可执行文件不存在: $Executable" }
$executablePath = (Resolve-Path -LiteralPath $Executable).Path
$hashProvider = [System.Security.Cryptography.SHA256]::Create()
try {
    $hashBytes = $hashProvider.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($executablePath.ToLowerInvariant()))
    $key = ([System.BitConverter]::ToString($hashBytes) -replace '-', '').Substring(0, 32)
} finally { $hashProvider.Dispose() }
$stateRoot = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'ExecutableManager' } else { Join-Path $HOME '.local/state/ExecutableManager' }
$stateDir = Join-Path $stateRoot $key
$pidFile = Join-Path $stateDir 'pid'
$argsFile = Join-Path $stateDir 'args.json'
$workdirFile = Join-Path $stateDir 'workdir.txt'
$stdoutLog = Join-Path $stateDir 'stdout.log'
$stderrLog = Join-Path $stateDir 'stderr.log'
$lockFile = Join-Path $stateDir 'control.lock'

function Get-ManagedProcess {
    if (-not (Test-Path -LiteralPath $pidFile)) { return $null }
    $parts = ((Get-Content -LiteralPath $pidFile -Raw).Trim() -split ' ')
    $savedPid = 0
    $savedTicks = 0L
    if ($parts.Count -ne 2 -or -not [int]::TryParse($parts[0], [ref]$savedPid) -or -not [long]::TryParse($parts[1], [ref]$savedTicks)) { return $null }
    $process = Get-Process -Id $savedPid -ErrorAction SilentlyContinue
    if ($null -eq $process) { return $null }
    # PID 可能被系统复用；启动时间必须与记录一致才允许终止。
    try { if ($process.StartTime.ToUniversalTime().Ticks -ne $savedTicks) { return $null } }
    catch { return $null }
    return $process
}

function Quote-WindowsArgument {
    param([string]$Value)
    if ($Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    # CreateProcess 接收单条命令行；逐项转义，保留空格、引号和结尾反斜杠。
    $escaped = [regex]::Replace($Value, '(\\*)"', { param($match) ($match.Groups[1].Value * 2) + '\"' })
    $escaped = [regex]::Replace($escaped, '(\\+)$', { param($match) '\' * ($match.Value.Length * 2) })
    return '"' + $escaped + '"'
}

function Start-ManagedProcess {
    param([string[]]$ArgumentsToUse)
    if ($null -eq $ArgumentsToUse) { $ArgumentsToUse = @() }
    $process = Get-ManagedProcess
    if ($null -ne $process) {
        Write-Host "程序已在运行，PID: $($process.Id)"
        return
    }
    New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
    Remove-Item -LiteralPath $pidFile -ErrorAction SilentlyContinue
    $workingDirectory = (Get-Location).Path
    # 保存参数和工作目录，供独立调用的 restart 沿用；程序配置仍由调用方管理。
    [System.IO.File]::WriteAllText($argsFile, (ConvertTo-Json -InputObject @($ArgumentsToUse) -Compress))
    [System.IO.File]::WriteAllText($workdirFile, $workingDirectory)
    $startOptions = @{
        FilePath = $executablePath
        WorkingDirectory = $workingDirectory
        RedirectStandardOutput = $stdoutLog
        RedirectStandardError = $stderrLog
        WindowStyle = 'Hidden'
        PassThru = $true
    }
    if ($ArgumentsToUse.Count -gt 0) {
        $startOptions.ArgumentList = (($ArgumentsToUse | ForEach-Object { Quote-WindowsArgument $_ }) -join ' ')
    }
    $process = Start-Process @startOptions
    Set-Content -LiteralPath $pidFile -Value "$($process.Id) $($process.StartTime.ToUniversalTime().Ticks)"
    Start-Sleep -Seconds 1
    $process.Refresh()
    if ($process.HasExited) {
        Remove-Item -LiteralPath $pidFile -ErrorAction SilentlyContinue
        throw "程序启动失败，请查看日志: $stdoutLog 和 $stderrLog"
    }
    Write-Host "程序已启动，PID: $($process.Id)；日志: $stdoutLog 和 $stderrLog"
}

function Stop-ManagedProcess {
    $process = Get-ManagedProcess
    if ($null -eq $process) {
        Remove-Item -LiteralPath $pidFile -ErrorAction SilentlyContinue
        Write-Host '程序未运行'
        return
    }
    # Windows 的 Stop-Process 会直接终止进程，不触发控制台程序的优雅退出。
    Stop-Process -Id $process.Id -ErrorAction Stop
    if (-not $process.WaitForExit(10000)) { throw "程序未在 10 秒内退出，PID: $($process.Id)" }
    Remove-Item -LiteralPath $pidFile -ErrorAction SilentlyContinue
    Write-Host '程序已停止'
}

function Show-ManagedStatus {
    $process = Get-ManagedProcess
    if ($null -eq $process) {
        Write-Host '程序未运行'
        return
    }
    Write-Host "程序正在运行，PID: $($process.Id)"
    Write-Host '正在查看日志；按 Ctrl+C 退出日志查看'
    $encodingChoice = if ($env:MANAGE_LOG_ENCODING) { $env:MANAGE_LOG_ENCODING.ToLowerInvariant() } else { 'utf8' }
    switch ($encodingChoice) {
        'utf8' { $tailEncoding = 'UTF8'; $readerEncoding = [System.Text.Encoding]::UTF8 }
        'oem' {
            $tailEncoding = 'Oem'
            $readerEncoding = [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
        }
        default { throw 'MANAGE_LOG_ENCODING 仅支持 utf8 或 oem' }
    }
    $readers = @()
    try {
        foreach ($entry in @(@{ Path = $stdoutLog; Name = 'stdout' }, @{ Path = $stderrLog; Name = 'stderr' })) {
            if (-not (Test-Path -LiteralPath $entry.Path)) { continue }
            Get-Content -LiteralPath $entry.Path -Tail 30 -Encoding $tailEncoding | ForEach-Object { Write-Host "[$($entry.Name)] $_" }
            # 共享读取允许后台程序继续写入，查看日志不会占用输出文件。
            $stream = [System.IO.File]::Open($entry.Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            [void]$stream.Seek(0, [System.IO.SeekOrigin]::End)
            $reader = [System.IO.StreamReader]::new($stream, $readerEncoding, $true)
            $readers += @{ Stream = $stream; Reader = $reader; Name = $entry.Name }
        }
        while ($true) {
            foreach ($entry in $readers) {
                while ($null -ne ($line = $entry.Reader.ReadLine())) { Write-Host "[$($entry.Name)] $line" }
            }
            if ($null -eq (Get-ManagedProcess)) { break }
            Start-Sleep -Milliseconds 500
        }
    } finally {
        foreach ($entry in $readers) { $entry.Reader.Dispose(); $entry.Stream.Dispose() }
    }
}

$controlLock = $null
if ($Action -ne 'status') {
    New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
    # 独占文件锁覆盖完整启停操作，防止两个终端同时启动同一程序。
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while ($null -eq $controlLock) {
        try { $controlLock = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None) }
        catch [System.IO.IOException] {
            if ([DateTime]::UtcNow -ge $deadline) { throw '等待程序管理锁超时' }
            Start-Sleep -Milliseconds 200
        }
    }
}
try {
    switch ($Action) {
        'start' { Start-ManagedProcess -ArgumentsToUse $ProgramArguments }
        'stop' { Stop-ManagedProcess }
        'status' { Show-ManagedStatus }
        'restart' {
            if ($ProgramArguments.Count -eq 0 -and (Test-Path -LiteralPath $argsFile)) {
                $ProgramArguments = @((Get-Content -LiteralPath $argsFile -Raw | ConvertFrom-Json))
            }
            if (Test-Path -LiteralPath $workdirFile) {
                Push-Location -LiteralPath ([System.IO.File]::ReadAllText($workdirFile))
                try { Stop-ManagedProcess; Start-ManagedProcess -ArgumentsToUse $ProgramArguments }
                finally { Pop-Location }
            } else {
                Stop-ManagedProcess
                Start-ManagedProcess -ArgumentsToUse $ProgramArguments
            }
        }
    }
} finally {
    if ($null -ne $controlLock) { $controlLock.Dispose() }
}
