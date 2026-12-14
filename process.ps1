# 通用 Windows 前台进程管理脚本；从 PowerShell 直接调用，无需批处理入口。
# 支持原生可执行文件，以及通过常见解释器启动的脚本文件。
# 临时文件直接保存在脚本目录的 tmp 文件夹。
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('start', 'stop', 'status', 'restart')]
    [string]$Action,
    [Parameter(Position = 1)]
    [string]$Executable,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ProgramArguments
)

$ErrorActionPreference = 'Stop'
if ($Action -in @('stop', 'status') -and $ProgramArguments.Count -gt 0) { throw 'stop 和 status 不接受程序参数' }
$scriptDirectory = $PSScriptRoot
$stateDir = Join-Path $scriptDirectory 'tmp'
$executableFile = Join-Path $stateDir 'executable.txt'
$pidFile = Join-Path $stateDir 'pid'
$argsFile = Join-Path $stateDir 'args.json'
$workdirFile = Join-Path $stateDir 'workdir.txt'
$commandLog = Join-Path $stateDir 'command.log'
$stdoutLog = Join-Path $stateDir 'stdout.log'
$stderrLog = Join-Path $stateDir 'stderr.log'
$lockFile = Join-Path $stateDir 'control.lock'

# 直接在这里指定目标程序日志的编码。
# 可选值：utf8（推荐）、gb18030（中文 Windows 程序常见编码）、oem（系统 OEM 编码）。
$LogEncodingName = 'utf8'

function Resolve-LogEncoding {
    switch ($LogEncodingName.ToLowerInvariant()) {
        'utf8' { return [System.Text.UTF8Encoding]::new($false) }
        'gb18030' { return [System.Text.Encoding]::GetEncoding(936) }
        'oem' { return [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage) }
        default { throw 'LogEncodingName 仅支持 utf8、gb18030 或 oem' }
    }
}

$script:LogEncoding = Resolve-LogEncoding

function Get-LogTail {
    param([string]$Path)
    $stream = $null
    $reader = $null
    $lines = [System.Collections.Generic.Queue[string]]::new()
    try {
        # 日志文件仍可能被后台程序占用，必须允许共享读写。
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $reader = [System.IO.StreamReader]::new($stream, $script:LogEncoding, $true)
        while ($null -ne ($line = $reader.ReadLine())) {
            if ($lines.Count -ge 30) { [void]$lines.Dequeue() }
            $lines.Enqueue($line)
        }
    } finally {
        if ($null -ne $reader) { $reader.Dispose() }
        elseif ($null -ne $stream) { $stream.Dispose() }
    }
    foreach ($line in $lines) { $line }
}

function Resolve-TargetPath {
    param([string]$Candidate)
    $source = '命令行参数'
    if ([string]::IsNullOrWhiteSpace($Candidate)) {
        $source = "记录文件 $executableFile"
        if (-not (Test-Path -LiteralPath $executableFile -PathType Leaf)) {
            throw "无法获取目标文件名称，请先执行 start <目标文件路径>"
        }
        try { $Candidate = [System.IO.File]::ReadAllText($executableFile).Trim() }
        catch { throw "无法读取目标文件记录: $executableFile" }
        if ([string]::IsNullOrWhiteSpace($Candidate)) {
            throw "无法从记录文件获取目标文件名称: $executableFile"
        }
    }
    if (-not (Test-Path -LiteralPath $Candidate -PathType Leaf)) {
        throw "$source 中的目标文件不存在或无法对应实际文件: $Candidate"
    }
    try { $resolvedPath = (Resolve-Path -LiteralPath $Candidate -ErrorAction Stop).Path }
    catch { throw "$source 中的目标文件无法解析为实际文件: $Candidate" }
    if ([string]::IsNullOrWhiteSpace($resolvedPath)) {
        throw "$source 中的目标文件无法解析为实际文件: $Candidate"
    }
    return $resolvedPath
}

if ($Action -eq 'start' -and [string]::IsNullOrWhiteSpace($Executable)) {
    throw 'start 必须指定可执行文件路径'
}

function Resolve-CommandPath {
    param([string[]]$Candidates)
    foreach ($candidate in @($Candidates)) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if ([System.IO.Path]::IsPathRooted($candidate) -or $candidate -match '[\\/]') {
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                try { return (Resolve-Path -LiteralPath $candidate -ErrorAction Stop).Path } catch { continue }
            }
            continue
        }
        $command = Get-Command $candidate -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $command -and -not [string]::IsNullOrWhiteSpace($command.Path)) {
            return $command.Path
        }
    }
    throw "未找到可用的启动程序: $($Candidates -join ', ')"
}

function Test-NativeExecutable {
    param([string]$Path)
    $extension = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    if ($extension -in @('.exe', '.com', '.scr')) { return $true }
    $stream = $null
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        $buffer = New-Object byte[] 2
        return ($stream.Read($buffer, 0, 2) -eq 2 -and $buffer[0] -eq 0x4d -and $buffer[1] -eq 0x5a)
    } catch {
        return $false
    } finally {
        if ($null -ne $stream) { $stream.Dispose() }
    }
}

function Find-VirtualEnvironment {
    param([string]$TargetPath)
    $searchRoots = @(
        (Split-Path -Parent $TargetPath),
        (Get-Location).Path
    )
    $visited = @{}
    foreach ($root in $searchRoots) {
        $current = $root
        while (-not [string]::IsNullOrWhiteSpace($current) -and -not $visited.ContainsKey($current)) {
            $visited[$current] = $true
            $candidate = Join-Path $current '.venv'
            if (Test-Path -LiteralPath $candidate -PathType Container) { return $candidate }
            $parent = Split-Path -Parent $current
            if ($parent -eq $current) { break }
            $current = $parent
        }
    }
    return $null
}

function Convert-ToPythonModuleName {
    param(
        [string]$TargetPath,
        [string]$ProjectRoot
    )
    $rootPath = ((Resolve-Path -LiteralPath $ProjectRoot -ErrorAction Stop).Path).TrimEnd('\') + '\'
    $targetResolvedPath = (Resolve-Path -LiteralPath $TargetPath -ErrorAction Stop).Path
    $relativeUri = ([System.Uri]$rootPath).MakeRelativeUri([System.Uri]$targetResolvedPath)
    $relativePath = [System.Uri]::UnescapeDataString($relativeUri.ToString()) -replace '/', '\'
    if ($relativePath -match '^\.\.(\\|$)') {
        throw "Python 文件不在虚拟环境项目目录内，无法转换为模块名: $TargetPath"
    }
    if ($relativePath -match '\.pyw$') {
        $modulePath = $relativePath.Substring(0, $relativePath.Length - 4)
    } elseif ($relativePath -match '\.py$') {
        $modulePath = $relativePath.Substring(0, $relativePath.Length - 3)
    } else {
        throw "Python 模块模式只支持 .py 或 .pyw 文件: $TargetPath"
    }
    $modulePath = $modulePath -replace '[\\/]', '.'
    $moduleParts = @($modulePath -split '\.')
    foreach ($part in $moduleParts) {
        if ($part -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
            throw "Python 文件路径包含非法模块名 '$part'，无法使用 -m: $TargetPath"
        }
    }
    return ($moduleParts -join '.')
}

function Resolve-PythonLaunchPlan {
    param(
        [string]$TargetPath,
        [string[]]$UserArguments
    )
    $venvPath = Find-VirtualEnvironment -TargetPath $TargetPath
    if ($null -ne $venvPath) {
        $projectRoot = Split-Path -Parent $venvPath
        $pythonPath = Join-Path $venvPath 'Scripts\python.exe'
        if (-not (Test-Path -LiteralPath $pythonPath -PathType Leaf)) {
            throw "检测到虚拟环境目录，但缺少 Windows Python 解释器: $pythonPath"
        }
        $moduleName = Convert-ToPythonModuleName -TargetPath $TargetPath -ProjectRoot $projectRoot
        return [pscustomobject]@{
            ExecutablePath = (Resolve-Path -LiteralPath $pythonPath).Path
            Arguments = @('-m', $moduleName) + @($UserArguments)
            WorkingDirectory = $projectRoot
        }
    }

    $launcherPath = Resolve-CommandPath @('python.exe', 'py.exe')
    return [pscustomobject]@{
        ExecutablePath = $launcherPath
        Arguments = @($TargetPath) + @($UserArguments)
        WorkingDirectory = $null
    }
}

function Get-ShebangPlan {
    param(
        [string]$TargetPath,
        [string[]]$UserArguments
    )
    $firstLine = Get-Content -LiteralPath $TargetPath -TotalCount 1 -ErrorAction SilentlyContinue
    if ([string]::IsNullOrWhiteSpace($firstLine) -or $firstLine -notmatch '^\s*#!\s*(?<body>.+)$') { return $null }

    $tokens = @($matches.body.Trim() -split '\s+')
    if ($tokens.Count -eq 0 -or [string]::IsNullOrWhiteSpace($tokens[0])) { return $null }
    $interpreter = $tokens[0]
    $interpreterArguments = @()
    if ([System.IO.Path]::GetFileName($interpreter) -eq 'env' -and $tokens.Count -gt 1) {
        $envIndex = 1
        if ($tokens[$envIndex] -eq '-S') { $envIndex++ }
        if ($envIndex -ge $tokens.Count) { return $null }
        $interpreter = $tokens[$envIndex]
        if ($tokens.Count -gt ($envIndex + 1)) { $interpreterArguments = @($tokens[($envIndex + 1)..($tokens.Count - 1)]) }
    } elseif ($tokens.Count -gt 1) {
        $interpreterArguments = @($tokens[1..($tokens.Count - 1)])
    }

    $interpreterName = [System.IO.Path]::GetFileName($interpreter)
    $launcherCandidates = @($interpreter, $interpreterName)
    if ($interpreterName -in @('python', 'python2', 'python3')) {
        $launcherCandidates = @($interpreter, $interpreterName, 'python.exe', 'py.exe')
    }
    try { $launcherPath = Resolve-CommandPath $launcherCandidates }
    catch { throw "脚本的 shebang 指定了 '$interpreter'，但未找到对应的解释器" }
    return [pscustomobject]@{
        ExecutablePath = $launcherPath
        Arguments = @($interpreterArguments) + @($TargetPath) + @($UserArguments)
        WorkingDirectory = $null
    }
}

function Resolve-LaunchPlan {
    param(
        [string]$TargetPath,
        [string[]]$UserArguments
    )
    $extension = [System.IO.Path]::GetExtension($TargetPath).ToLowerInvariant()
    $launcherCandidates = @()
    $launcherPrefix = @()
    switch ($extension) {
        '.py' { return (Resolve-PythonLaunchPlan -TargetPath $TargetPath -UserArguments $UserArguments) }
        '.pyw' { return (Resolve-PythonLaunchPlan -TargetPath $TargetPath -UserArguments $UserArguments) }
        '.js' { $launcherCandidates = @('node.exe') }
        '.mjs' { $launcherCandidates = @('node.exe') }
        '.cjs' { $launcherCandidates = @('node.exe') }
        '.sh' { $launcherCandidates = @('bash.exe', 'sh.exe') }
        '.bash' { $launcherCandidates = @('bash.exe') }
        '.ps1' { $launcherCandidates = @('pwsh.exe', 'powershell.exe'); $launcherPrefix = @('-NoProfile', '-File') }
        '.bat' { $launcherCandidates = @('cmd.exe'); $launcherPrefix = @('/d', '/s', '/c') }
        '.cmd' { $launcherCandidates = @('cmd.exe'); $launcherPrefix = @('/d', '/s', '/c') }
        '.rb' { $launcherCandidates = @('ruby.exe') }
        '.pl' { $launcherCandidates = @('perl.exe') }
        '.php' { $launcherCandidates = @('php.exe') }
        '.lua' { $launcherCandidates = @('lua.exe') }
        '.r' { $launcherCandidates = @('Rscript.exe') }
        '.jar' { $launcherCandidates = @('java.exe'); $launcherPrefix = @('-jar') }
        '.go' { $launcherCandidates = @('go.exe'); $launcherPrefix = @('run') }
        default { }
    }
    if ($launcherCandidates.Count -gt 0) {
        $launcherPath = Resolve-CommandPath $launcherCandidates
        return [pscustomobject]@{
            ExecutablePath = $launcherPath
            Arguments = @($launcherPrefix) + @($TargetPath) + @($UserArguments)
            WorkingDirectory = $null
        }
    }

    $shebangPlan = Get-ShebangPlan -TargetPath $TargetPath -UserArguments $UserArguments
    if ($null -ne $shebangPlan) { return $shebangPlan }

    if (Test-NativeExecutable $TargetPath) {
        return [pscustomobject]@{
            ExecutablePath = $TargetPath
            Arguments = @($UserArguments)
            WorkingDirectory = $null
        }
    }
    throw "无法识别目标文件类型，且不是 Windows 原生可执行文件: $TargetPath"
}

$targetPath = Resolve-TargetPath $Executable
if ($null -eq $ProgramArguments) { $userArguments = @() } else { $userArguments = @($ProgramArguments) }
if ($Action -eq 'restart' -and $userArguments.Count -eq 0 -and (Test-Path -LiteralPath $argsFile)) {
    $savedArguments = @(Get-Content -LiteralPath $argsFile -Raw | ConvertFrom-Json)
    $userArguments = @($savedArguments)
}
$launchPlan = $null
if ($Action -in @('start', 'restart')) {
    $launchPlan = Resolve-LaunchPlan -TargetPath $targetPath -UserArguments $userArguments
}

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

function Format-WindowsCommandLine {
    param(
        [string]$LaunchPath,
        [string[]]$LaunchArguments
    )
    return ((@($LaunchPath) + @($LaunchArguments)) | ForEach-Object { Quote-WindowsArgument ([string]$_) }) -join ' '
}

function Start-ManagedProcess {
    param(
        [string]$LaunchPath,
        [string[]]$LaunchArguments,
        [string[]]$ArgumentsToPersist,
        [string]$TargetPath,
        [string]$LaunchWorkingDirectory
    )
    if ($null -eq $LaunchArguments) { $LaunchArguments = @() }
    if ($null -eq $ArgumentsToPersist) { $ArgumentsToPersist = @() }
    $process = Get-ManagedProcess
    if ($null -ne $process) {
        Write-Host "程序已在运行，PID: $($process.Id)"
        return
    }
    New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
    Remove-Item -LiteralPath $pidFile -ErrorAction SilentlyContinue
    $workingDirectory = if ([string]::IsNullOrWhiteSpace($LaunchWorkingDirectory)) { (Get-Location).Path } else { $LaunchWorkingDirectory }
    # 保存参数和工作目录，供独立调用的 restart 沿用；程序配置仍由调用方管理。
    [System.IO.File]::WriteAllText($argsFile, (ConvertTo-Json -InputObject @($ArgumentsToPersist) -Compress))
    [System.IO.File]::WriteAllText($workdirFile, $workingDirectory)
    $commandLine = Format-WindowsCommandLine -LaunchPath $LaunchPath -LaunchArguments $LaunchArguments
    $commandLogLine = "启动命令为: `"$commandLine`"$([Environment]::NewLine)"
    [System.IO.File]::AppendAllText($commandLog, $commandLogLine, [System.Text.Encoding]::UTF8)
    Write-Host "启动命令为: `"$commandLine`""
    $startOptions = @{
        FilePath = $LaunchPath
        WorkingDirectory = $workingDirectory
        RedirectStandardOutput = $stdoutLog
        RedirectStandardError = $stderrLog
        WindowStyle = 'Hidden'
        PassThru = $true
    }
    if ($LaunchArguments.Count -gt 0) {
        $startOptions.ArgumentList = (($LaunchArguments | ForEach-Object { Quote-WindowsArgument $_ }) -join ' ')
    }
    $process = Start-Process @startOptions
    Set-Content -LiteralPath $pidFile -Value "$($process.Id) $($process.StartTime.ToUniversalTime().Ticks)"
    Start-Sleep -Seconds 1
    $process.Refresh()
    if ($process.HasExited) {
        Remove-Item -LiteralPath $pidFile -ErrorAction SilentlyContinue
        throw "程序启动失败，请查看日志: $stdoutLog 和 $stderrLog"
    }
    [System.IO.File]::WriteAllText($executableFile, $TargetPath)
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
    if (Test-Path -LiteralPath $commandLog) {
        Get-Content -LiteralPath $commandLog -Tail 1 | ForEach-Object { Write-Host "[command] $_" }
    }
    Write-Host '正在查看日志；按 Ctrl+C 退出日志查看'
    $readers = @()
    try {
        foreach ($entry in @(@{ Path = $stdoutLog; Name = 'stdout' }, @{ Path = $stderrLog; Name = 'stderr' })) {
            if (-not (Test-Path -LiteralPath $entry.Path)) { continue }
            Get-LogTail -Path $entry.Path | ForEach-Object { Write-Host "[$($entry.Name)] $_" }
            # 共享读取允许后台程序继续写入，查看日志不会占用输出文件。
            $stream = [System.IO.File]::Open($entry.Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            [void]$stream.Seek(0, [System.IO.SeekOrigin]::End)
            $reader = [System.IO.StreamReader]::new($stream, $script:LogEncoding, $true)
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
        'start' {
            Start-ManagedProcess -LaunchPath $launchPlan.ExecutablePath -LaunchArguments $launchPlan.Arguments -ArgumentsToPersist $userArguments -TargetPath $targetPath -LaunchWorkingDirectory $launchPlan.WorkingDirectory
        }
        'stop' { Stop-ManagedProcess }
        'status' { Show-ManagedStatus }
        'restart' {
            if (Test-Path -LiteralPath $workdirFile) {
                Push-Location -LiteralPath ([System.IO.File]::ReadAllText($workdirFile))
                try { Stop-ManagedProcess; Start-ManagedProcess -LaunchPath $launchPlan.ExecutablePath -LaunchArguments $launchPlan.Arguments -ArgumentsToPersist $userArguments -TargetPath $targetPath -LaunchWorkingDirectory $launchPlan.WorkingDirectory }
                finally { Pop-Location }
            } else {
                Stop-ManagedProcess
                Start-ManagedProcess -LaunchPath $launchPlan.ExecutablePath -LaunchArguments $launchPlan.Arguments -ArgumentsToPersist $userArguments -TargetPath $targetPath -LaunchWorkingDirectory $launchPlan.WorkingDirectory
            }
        }
    }
} finally {
    if ($null -ne $controlLock) { $controlLock.Dispose() }
}
