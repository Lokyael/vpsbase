#requires -Version 7.0
<#
.SYNOPSIS
    应用生命周期域私有高速并发下载引擎 (aria2 专属)
.DESCRIPTION
    唯一锚定 Scoop 根目录 aria2c.exe 执行多线程并发下载（禁用 --async-dns 依托 Windows 原生解析栈），
    并发异步排空 stderr 防死锁，支持总超时强杀子进程树、句柄释放与终态字节阈值校验。
.PARAMETER Url
    待下载资源的 HTTP/HTTPS 绝对 URL。
.PARAMETER OutFile
    本地目标文件绝对路径。
.PARAMETER Description
    控制台展示用文件描述（默认 "文件"）。
.PARAMETER MinBytes
    终态最小字节数阈值（默认 1024）。
.PARAMETER TimeoutSec
    单次传输超时秒数（默认 300）。
.PARAMETER Connections
    aria2 并发连接与分段数（默认 8）。
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Url,

    [Parameter(Mandatory = $true)]
    [string]$OutFile,

    [string]$Description = "文件",

    [long]$MinBytes = 1024,

    [int]$TimeoutSec = 300,

    [int]$Connections = 8
)

$ErrorActionPreference = "Stop"

# 1. 嗅探 aria2c 依赖 (严格唯一锚定 Scoop 根目录，零 PATH 兜底降级)
$scoopRoot = if ($env:SCOOP -and (Test-Path -LiteralPath $env:SCOOP -PathType Container)) { $env:SCOOP } else { "D:\prog\scoop" }
$aria2Candidates = @(
    (Join-Path $scoopRoot "shims\aria2c.exe"),
    (Join-Path $scoopRoot "apps\aria2\current\aria2c.exe")
)
$aria2Exe = $aria2Candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1

if (-not $aria2Exe -or -not (Test-Path -LiteralPath $aria2Exe -PathType Leaf)) {
    throw "【依赖缺失】未在 Scoop 根目录 [$scoopRoot] 检测到 aria2c 下载引擎！本脚本强依赖 Scoop 托管的 aria2 进行多线程并发下载，请先就绪 Scoop 并安装: scoop install aria2"
}

# 2. 准备目录与清理旧残留
$destDir = Split-Path -Path $OutFile -Parent
if ($destDir -and -not (Test-Path -LiteralPath $destDir -PathType Container)) {
    New-Item -ItemType Directory -Path $destDir -Force -ErrorAction Stop | Out-Null
}
$fileName = Split-Path -Path $OutFile -Leaf
$aria2Control = "$OutFile.aria2"

if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force -ErrorAction Stop }
if (Test-Path -LiteralPath $aria2Control) { Remove-Item -LiteralPath $aria2Control -Force -ErrorAction Stop }

Write-Host "↦ 正在通过 aria2 并发下载 $Description..." -ForegroundColor Cyan

# 3. 构造参数并通过进程宿主捕获流式输出，实施高信噪比精炼呈现
$cleanDestDir = if ($destDir.Length -gt 3) { $destDir.TrimEnd('\') } else { $destDir }

$pinfo = [System.Diagnostics.ProcessStartInfo]::new($aria2Exe)
$pinfo.RedirectStandardOutput = $true
$pinfo.RedirectStandardError = $true
$pinfo.UseShellExecute = $false
$pinfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
$pinfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8

@(
    "-x", "$Connections",
    "-s", "$Connections",
    "-j", "$Connections",
    "--file-allocation=none",
    "--allow-overwrite=true",
    "--auto-file-renaming=false",
    "--connect-timeout=30",
    "--timeout=$TimeoutSec",
    "--console-log-level=warn",
    "--download-result=hide",
    "--async-dns=false",
    "-d", $cleanDestDir,
    "-o", $fileName,
    $Url
) | ForEach-Object { $pinfo.ArgumentList.Add($_) }

$proc = $null
$errLines = [System.Collections.Generic.List[string]]::new()
$hasReadout = $false
$lastPrintTime = [System.DateTime]::MinValue
$timedOut = $false
$exitCode = -1
$wrapperTimeoutSec = [Math]::Max(30, $TimeoutSec + 30)
$deadline = [System.DateTime]::UtcNow.AddSeconds($wrapperTimeoutSec)

try {
    $proc = [System.Diagnostics.Process]::Start($pinfo)
    # 并发异步排空 StandardError，杜绝子进程 stderr 缓冲区满导致的管道死锁
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    while ($true) {
        $remainingMs = [int][Math]::Ceiling(($deadline - [System.DateTime]::UtcNow).TotalMilliseconds)
        if ($remainingMs -le 0) {
            $timedOut = $true
            break
        }
        $readTask = $proc.StandardOutput.ReadLineAsync()
        if (-not $readTask.Wait($remainingMs)) {
            $timedOut = $true
            break
        }
        $rawLine = $readTask.Result
        if ($null -eq $rawLine) { break }
        if ([string]::IsNullOrWhiteSpace($rawLine)) { continue }
        $line = $rawLine.Trim()

        # 精确正则匹配 aria2 原生进度字段: [#gid transferred/total(pct%) CN:x DL:speed ETA:time]
        if ($line -match '^\[#\w+\s+(?<transferred>[^\(]+)\((?<pct>[^\)]+)\).*?(?:CN:(?<cn>\d+)).*?DL:(?<speed>[^\s\]]+)(?:\s+ETA:(?<eta>[^\s\]]+))?\]') {
            $hasReadout = $true
            $now = [System.DateTime]::UtcNow
            if (($now - $lastPrintTime).TotalMilliseconds -ge 120) {
                $lastPrintTime = $now
                $pct = $Matches['pct'].Trim()
                $transferred = $Matches['transferred'].Trim()
                $speed = $Matches['speed'].Trim()
                $etaStr = if ($Matches['eta']) { " | 剩余: $($Matches['eta'].Trim())" } else { "" }
                $cnStr = if ($Matches['cn']) { " | 并发: $($Matches['cn'].Trim())" } else { "" }
                $statusLine = "   ↦ 进度: {0,4} ({1}) [速度: {2}/s{3}{4}]" -f $pct, $transferred, $speed, $etaStr, $cnStr
                Write-Host -NoNewline ("`r" + $statusLine.PadRight(90))
            }
        } elseif ($line -match '\[ERROR\]|errorCode=') {
            $errLines.Add($line)
        }
    }

    if ($timedOut) {
        try { if (-not $proc.HasExited) { $proc.Kill($true) } } catch { Write-Warning "终止超时 aria2c 进程失败: $($_.Exception.Message)" }
        [void]$proc.WaitForExit(5000)
    } else {
        $waitMs = [Math]::Max(1000, [int][Math]::Ceiling(($deadline - [System.DateTime]::UtcNow).TotalMilliseconds))
        if (-not $proc.WaitForExit($waitMs)) {
            $timedOut = $true
            try { if (-not $proc.HasExited) { $proc.Kill($true) } } catch { Write-Warning "终止超时 aria2c 进程失败: $($_.Exception.Message)" }
            [void]$proc.WaitForExit(5000)
        }
    }

    if ($stderrTask.Wait(5000)) {
        $stdErr = $stderrTask.Result
        if (-not [string]::IsNullOrWhiteSpace($stdErr)) { $errLines.Add($stdErr.Trim()) }
    }

    if ($proc.HasExited) { $exitCode = $proc.ExitCode }
} finally {
    if ($null -ne $proc) { $proc.Dispose() }
}

if ($hasReadout) { Write-Host "" }

function Remove-Aria2Artifacts {
    param([string]$FilePath, [string]$ControlPath)
    foreach ($p in @($FilePath, $ControlPath)) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            try { Remove-Item -LiteralPath $p -Force -ErrorAction Stop }
            catch { Write-Warning "清理 aria2 临时文件失败 [$p]: $($_.Exception.Message)" }
        }
    }
}

# 4. 超时、退出代码与完整性硬校验 (Fail-Fast 抛错)
if ($timedOut) {
    Remove-Aria2Artifacts -FilePath $OutFile -ControlPath $aria2Control
    throw "下载 $Description 超时: aria2c 超过总时限 (${wrapperTimeoutSec} 秒) 未完成。"
}

if ($exitCode -ne 0) {
    Remove-Aria2Artifacts -FilePath $OutFile -ControlPath $aria2Control
    $errMsg = if ($errLines.Count -gt 0) { ($errLines | Select-Object -Unique) -join '; ' } else { "进程退出代码: $exitCode" }
    throw "下载 $Description 失败: aria2c 异常退出 (代码 $exitCode)。详情: $errMsg"
}

if (-not (Test-Path -LiteralPath $OutFile -PathType Leaf) -or ((Get-Item -LiteralPath $OutFile -ErrorAction Stop).Length -lt $MinBytes)) {
    Remove-Aria2Artifacts -FilePath $OutFile -ControlPath $aria2Control
    throw "下载 $Description 失败: 产物不存在或未达到有效字节阈值 ($MinBytes 字节)。"
}

Write-Host "   ✓ 下载成功 ($([math]::Round((Get-Item -LiteralPath $OutFile -ErrorAction Stop).Length / 1MB, 2)) MB)" -ForegroundColor Green
return
