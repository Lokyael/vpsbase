#requires -Version 7.0
<#
.SYNOPSIS
    Windows Terminal 与现代 PowerShell 7 终端底座
.DESCRIPTION
    面向 Windows 11 预装 Windows Terminal 执行按片幂等调优：严格 1:1 四字重装配 Maple Mono NL NFMono CN 字体，
    原子读写回读 settings.json 锁定 pwsh 7 与外观基线，并在 $PROFILE 维护 pwsh-history-search 托管块。
    Check 只读；Sync 与 Uninstall 运行中阻断不强杀；Uninstall 对称剥离受控项并保留共享字体，经 HumanHandoff 输出手动移除命令。
.PARAMETER Action
    操作模式：Sync（默认）、Check、Uninstall。
.PARAMETER Force
    配合 Sync 强制重跑字体、settings.json 与 $PROFILE 对齐。
#>

[CmdletBinding()]
param(
    [ValidateSet("Sync", "Check", "Uninstall")]
    [string]$Action = "Sync",

    [switch]$Force
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

# ==============================================================================
# 1. 运行时环境硬门禁与权限安全防御
# ==============================================================================

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(544)
if (-not $isAdmin -and $Action -ne "Check") {
    throw "【权限错误】Windows Terminal 终端底座配置涉及系统级字体注册，请在提升的管理员 pwsh 会话中执行！"
}

if ($Action -ne "Check") {
    $desktopUser = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    if ([string]::IsNullOrWhiteSpace($desktopUser) -or $desktopUser -ine $currentUser) {
        throw "【跨账号提权阻断】当前终端运行身份 [$currentUser] 与桌面登录用户 [$desktopUser] 不一致或桌面会话身份无法确认；请直接在桌面登录用户会话中以管理员身份运行。"
    }
}

# ==============================================================================
# 2. 内部路径嗅探与辅助函数
# ==============================================================================
$AppName      = "Windows Terminal 现代终端底座"
$scoopRoot    = if ($env:SCOOP -and (Test-Path $env:SCOOP)) { $env:SCOOP } else { "D:\prog\scoop" }

$internalDrives = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
try {
    $disks = Get-Disk -ErrorAction Stop | Where-Object { $_.BusType -ne 'USB' }
    $partitions = $disks | Get-Partition -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter }
    foreach ($p in $partitions) { [void]$internalDrives.Add("$($p.DriveLetter):") }
} catch {
    [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq 'Fixed' } | ForEach-Object {
        [void]$internalDrives.Add($_.Name.TrimEnd('\'))
    }
}

$testInternalValid = {
    param([string]$path)
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }
    if (-not (Test-Path -Path $path -PathType Leaf)) { return $false }
    $root = [System.IO.Path]::GetPathRoot($path).TrimEnd('\')
    return $internalDrives.Contains($root)
}

$wtSettings = "$env:LOCALAPPDATA\Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json"
if (-not (Test-Path $wtSettings)) {
    $altWt = "$env:LOCALAPPDATA\Microsoft\Windows Terminal\settings.json"
    if (Test-Path $altWt) { $wtSettings = $altWt }
}

$pwshCandidates = @(
    (Join-Path $scoopRoot "apps\pwsh\current\pwsh.exe"),
    (Join-Path $scoopRoot "shims\pwsh.exe"),
    "$env:ProgramFiles\PowerShell\7\pwsh.exe"
)
$pwshExe = $pwshCandidates | Where-Object { & $testInternalValid $_ } | Select-Object -First 1

$regHklm = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts"

# 严格 1:1 四字重字体契约 (文件名 <-> HKLM Fonts 唯一规范显示名)
$MapleFontSpec = [ordered]@{
    'MapleMonoNL-NFMono-CN-Regular.ttf'    = 'Maple Mono NL NFMono CN (TrueType)'
    'MapleMonoNL-NFMono-CN-Bold.ttf'       = 'Maple Mono NL NFMono CN Bold (TrueType)'
    'MapleMonoNL-NFMono-CN-Italic.ttf'     = 'Maple Mono NL NFMono CN Italic (TrueType)'
    'MapleMonoNL-NFMono-CN-BoldItalic.ttf' = 'Maple Mono NL NFMono CN Bold Italic (TrueType)'
}

function Test-ValidFontMagicBytes {
    param([Parameter(Mandatory)][string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return $false }
    $item = Get-Item -LiteralPath $FilePath -ErrorAction Stop
    if ($item.Length -lt 12) { return $false }
    $fs = [System.IO.File]::OpenRead($FilePath)
    try {
        $buf = New-Object byte[] 4
        if ($fs.Read($buf, 0, 4) -ne 4) { return $false }
        $isTtf = ($buf[0] -eq 0x00 -and $buf[1] -eq 0x01 -and $buf[2] -eq 0x00 -and $buf[3] -eq 0x00)
        $isOtf = ($buf[0] -eq 0x4F -and $buf[1] -eq 0x54 -and $buf[2] -eq 0x54 -and $buf[3] -eq 0x4F)
        return ($isTtf -or $isOtf)
    } finally {
        $fs.Dispose()
    }
}

$testFontInstalled = {
    $fontsDir = Join-Path $env:SystemRoot "Fonts"
    $hklm = Get-ItemProperty -LiteralPath $regHklm -ErrorAction SilentlyContinue
    if ($null -eq $hklm) { return $false }
    foreach ($fileName in $MapleFontSpec.Keys) {
        $fontFile = Join-Path $fontsDir $fileName
        if (-not (Test-Path -LiteralPath $fontFile -PathType Leaf)) { return $false }
        if ((Get-Item -LiteralPath $fontFile -ErrorAction Stop).Length -le 0) { return $false }
        $regName = $MapleFontSpec[$fileName]
        $prop = $hklm.PSObject.Properties[$regName]
        if ($null -eq $prop -or [string]$prop.Value -ine $fileName) { return $false }
    }
    return $true
}
$hasMapleFont = (& $testFontInstalled)

function Assert-AppStopped {
    if (Get-Process -ErrorAction Stop | Where-Object ProcessName -in @('WindowsTerminal')) {
        throw 'Windows Terminal 仍在运行，请保存终端会话并自行退出后重新执行。'
    }
}

function Read-TerminalSettingsJson {
    param([Parameter(Mandatory)][string]$Path)
    $rawContent = [System.IO.File]::ReadAllText($Path, [System.Text.UTF8Encoding]::new($false))
    if ([string]::IsNullOrWhiteSpace($rawContent)) {
        throw "Windows Terminal 配置文件 [$Path] 内容为空，拒绝初始化或覆盖。"
    }
    $parsed = ConvertFrom-Json -InputObject $rawContent -NoEnumerate -Depth 100 -ErrorAction Stop
    if ($parsed -isnot [System.Management.Automation.PSCustomObject]) {
        throw "Windows Terminal 配置文件 [$Path] 根结构必须为 JSON 对象。"
    }
    if ($null -ne $parsed.profiles -and $parsed.profiles -isnot [System.Management.Automation.PSCustomObject]) {
        throw "Windows Terminal 配置文件 [$Path] 的 profiles 字段必须为 JSON 对象。"
    }
    if ($null -ne $parsed.profiles -and $null -ne $parsed.profiles.list -and $parsed.profiles.list -isnot [array]) {
        throw "Windows Terminal 配置文件 [$Path] 的 profiles.list 字段必须为 JSON 数组。"
    }
    return $parsed
}

function Write-TerminalSettingsJson {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][PSCustomObject]$Settings
    )
    $finalJsonStr = $Settings | ConvertTo-Json -Depth 100 -WarningAction Stop -ErrorAction Stop
    $parent = Split-Path -Path ([IO.Path]::GetFullPath($Path)) -Parent
    [void][IO.Directory]::CreateDirectory($parent)
    $temporary = Join-Path $parent ('.settings-' + [Guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllText($temporary, $finalJsonStr, [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::Move($temporary, $Path, $true)
    } finally {
        if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
    }
    return (Read-TerminalSettingsJson -Path $Path)
}

function Invoke-DownloadFile {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$OutFile,
        [string]$Description = "文件",
        [long]$MinBytes = 1024,
        [int]$TimeoutSec = 300
    )

    $tool = Join-Path $PSScriptRoot "..\_shared\_aria2.ps1"
    if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) {
        throw "未在应用域定位到核心下载引擎: _aria2.ps1，请确保仓库完整性！"
    }

    & $tool -Url $Url -OutFile $OutFile -Description $Description -MinBytes $MinBytes -TimeoutSec $TimeoutSec
}

function Install-MapleFontKit {
    Write-Host "[*] 正在从 assets 资产分支拉取工作站等宽字体预编译包 (Maple Mono NL NFMono CN)..." -ForegroundColor Cyan
    $tempZip = Join-Path $env:TEMP ("MapleMonoNL-" + [Guid]::NewGuid().ToString("N") + ".zip")
    $tempSandboxDir = Join-Path $env:TEMP ("MapleMonoNL-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tempSandboxDir -Force -ErrorAction Stop | Out-Null

    try {
        # 工作站等宽字体定制编译产物 (托管于 assets 独立分支)
        $fontZipUrl = "https://raw.githubusercontent.com/Lokyael/vpsbase/assets/latest-maple-mono-nl.zip"
        Invoke-DownloadFile -Url $fontZipUrl -OutFile $tempZip -Description "Maple Mono NL 等宽字体包" -MinBytes (1024 * 1024) -TimeoutSec 300
        Write-Host "   - 正在解包字体压缩包并按四字重契约核验字体文件..." -ForegroundColor Gray
        Expand-Archive -LiteralPath $tempZip -DestinationPath $tempSandboxDir -Force -ErrorAction Stop

        # 严格 1:1 匹配 4 个规范字重文件（不回退任意 .ttf/.otf）
        $resolvedFonts = [ordered]@{}
        foreach ($expectedName in $MapleFontSpec.Keys) {
            $matches = @(Get-ChildItem -LiteralPath $tempSandboxDir -Recurse -File -ErrorAction Stop | Where-Object { $_.Name -ieq $expectedName })
            if ($matches.Count -ne 1) {
                throw "字体包未满足 4 字重规范契约：期望唯一文件 [$expectedName]，实际匹配 $($matches.Count) 个。"
            }
            if (-not (Test-ValidFontMagicBytes -FilePath $matches[0].FullName)) {
                throw "字体文件魔数或体积校验失败: $($matches[0].FullName)"
            }
            $resolvedFonts[$expectedName] = $matches[0]
        }

        $fontsTargetDir = Join-Path $env:SystemRoot "Fonts"
        $regPath = $regHklm

        if (-not ('FontManager' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class FontManager {
    [DllImport("gdi32.dll", EntryPoint="AddFontResourceW", SetLastError=true)]
    public static extern int AddFontResource([In, MarshalAs(UnmanagedType.LPWStr)] string lpFileName);
    [DllImport("gdi32.dll", EntryPoint="RemoveFontResourceW", SetLastError=true)]
    public static extern int RemoveFontResource([In, MarshalAs(UnmanagedType.LPWStr)] string lpFileName);
    [DllImport("user32.dll", EntryPoint="SendMessageTimeoutW", SetLastError=true)]
    public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
}
"@ -ErrorAction Stop
        }

        foreach ($fileName in $MapleFontSpec.Keys) {
            $srcFile = $resolvedFonts[$fileName]
            $dest = Join-Path $fontsTargetDir $fileName
            Copy-Item -LiteralPath $srcFile.FullName -Destination $dest -Force -ErrorAction Stop

            $regName = $MapleFontSpec[$fileName]
            Set-ItemProperty -LiteralPath $regPath -Name $regName -Value $fileName -Force -ErrorAction Stop
            $added = [FontManager]::AddFontResource($dest)
            if ($added -le 0) {
                throw "GDI 注册字体资源失败 (AddFontResourceW 返回 $added): $dest"
            }
        }

        [UIntPtr]$sendResult = [UIntPtr]::Zero
        [void][FontManager]::SendMessageTimeout([IntPtr]0xffff, 0x001D, [IntPtr]::Zero, [IntPtr]::Zero, 0x0002, 5000, [ref]$sendResult)

        if (-not (& $testFontInstalled)) {
            throw "Maple Mono NL NFMono CN 四字重字体安装后物理文件与 HKLM 注册表终态校验失败。"
        }

        Write-Host "  ✓ Maple Mono NL NFMono CN 四字重等宽字体已装配并通过终态核验" -ForegroundColor Green
        Write-Information -Tags HumanHandoff -InformationAction Continue -MessageData '若 Windows Terminal 处于打开状态，请保存终端工作并自行退出、重新打开，使 DirectWrite 加载新字体。'
    } finally {
        if (Test-Path -LiteralPath $tempZip) {
            try { Remove-Item -LiteralPath $tempZip -Force -ErrorAction Stop }
            catch { Write-Warning "清理字体临时压缩包失败 [$tempZip]: $($_.Exception.Message)" }
        }
        if (Test-Path -LiteralPath $tempSandboxDir) {
            try { Remove-Item -LiteralPath $tempSandboxDir -Recurse -Force -ErrorAction Stop }
            catch { Write-Warning "清理字体临时解压目录失败 [$tempSandboxDir]: $($_.Exception.Message)" }
        }
    }
}

function Get-ManagedConfigBlockMatch([string]$Text, [string]$BlockTag) {
    $start = "# >>> managed: $BlockTag >>>"
    $end = "# <<< managed: $BlockTag <<<"
    $tokens = $null; $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) { throw 'PowerShell Profile 无法解析，请修正语法后重试。' }
    # 只认可真实的整行注释，避免改写 here-string 中的同名标记。
    $markers = @($tokens | Where-Object { $_.Kind -eq 'Comment' -and $_.Extent.StartColumnNumber -eq 1 -and $_.Text -cin @($start, $end) })
    if ($markers.Count -eq 0) { return }
    if ($markers.Count -ne 2 -or $markers[0].Text -cne $start -or $markers[1].Text -cne $end) {
        throw "PowerShell Profile 托管块 [$BlockTag] 边界重复或不完整，请检查对应标记。"
    }
    $first = $markers[0].Extent.StartOffset
    $bodyStart = $Text.IndexOf([char]10, $markers[0].Extent.EndOffset) + 1
    $blockEnd = $markers[1].Extent.EndOffset
    if ($blockEnd -lt $Text.Length -and $Text[$blockEnd] -eq "`r") { $blockEnd++ }
    if ($blockEnd -lt $Text.Length -and $Text[$blockEnd] -eq "`n") { $blockEnd++ }
    return [pscustomobject]@{
        Index = $first; Length = $blockEnd - $first
        Body = $Text.Substring($bodyStart, $markers[1].Extent.StartOffset - $bodyStart)
    }
}

function Test-ManagedConfigBlock([string]$FilePath, [string]$BlockTag, [string]$BlockContent) {
    if (-not (Test-Path -LiteralPath $FilePath)) { return $false }
    $existing = [IO.File]::ReadAllText($FilePath, [Text.UTF8Encoding]::new($false, $true))
    $block = Get-ManagedConfigBlockMatch $existing $BlockTag
    return ($null -ne $block -and [string]::Equals($block.Body.Replace("`r`n", "`n"), ($BlockContent.Replace("`r`n", "`n") + "`n"), [StringComparison]::Ordinal))
}

function Update-ManagedConfigFile([string]$FilePath, [string]$BlockTag, [string]$BlockContent) {
    if ([string]::IsNullOrWhiteSpace($FilePath)) { throw 'FilePath 不可为空' }
    if (Test-ManagedConfigBlock $FilePath $BlockTag $BlockContent) { return }

    $encoding = [Text.UTF8Encoding]::new($false, $true)
    $existing = if (Test-Path -LiteralPath $FilePath) { [IO.File]::ReadAllText($FilePath, $encoding) } else { '' }
    $block = Get-ManagedConfigBlockMatch $existing $BlockTag
    $body = $BlockContent.Replace("`r`n", "`n").Replace("`n", "`r`n")
    $injection = "# >>> managed: $BlockTag >>>`r`n$body`r`n# <<< managed: $BlockTag <<<`r`n"
    if ($null -ne $block) {
        $newContent = $existing.Remove($block.Index, $block.Length).Insert($block.Index, $injection)
    } else {
        $separator = if ($existing.Length -eq 0) { '' } elseif ($existing.EndsWith("`n")) { "`r`n" } else { "`r`n`r`n" }
        $newContent = $existing + $separator + $injection
    }
    [void][IO.Directory]::CreateDirectory((Split-Path -Path $FilePath -Parent))
    [IO.File]::WriteAllText($FilePath, $newContent, $encoding)
}

function Remove-ManagedConfigBlock([string]$FilePath, [string]$BlockTag) {
    if (-not (Test-Path -LiteralPath $FilePath)) { return }
    $encoding = [Text.UTF8Encoding]::new($false, $true)
    $existing = [IO.File]::ReadAllText($FilePath, $encoding)
    $block = Get-ManagedConfigBlockMatch $existing $BlockTag
    if ($null -eq $block) { return }
    $cleaned = $existing.Remove($block.Index, $block.Length)
    if ([string]::IsNullOrWhiteSpace($cleaned)) {
        Remove-Item -LiteralPath $FilePath -ErrorAction Stop
    } else {
        [IO.File]::WriteAllText($FilePath, $cleaned, $encoding)
    }
}

function Set-OrAddProperty($item, [string]$name, $value) {
    if ($item -is [System.Collections.IDictionary]) {
        $item[$name] = $value
    } else {
        if ($item.PSObject.Properties.Match($name).Count -gt 0) {
            $item.$name = $value
        } else {
            $item | Add-Member -MemberType NoteProperty -Name $name -Value $value -Force
        }
    }
}

function Get-TerminalShellProfiles {
    param([string]$PwshPath)
    if ([string]::IsNullOrWhiteSpace($PwshPath)) {
        throw "未定位到内置磁盘上的 PowerShell 7，无法配置默认 Shell；未写入终端配置或安装字体。"
    }
    return ,@(
        [PSCustomObject]@{
            guid = $GUID_PWSH; name = "PowerShell 7"; commandline = "`"$PwshPath`" -NoLogo"
            hidden = $false; icon = "ms-appx:///ProfileIcons/$GUID_PWSH.png"
        }
    )
}

function Test-TerminalShellProfile {
    param([object[]]$Profiles, $Expected)
    $matches = @($Profiles | Where-Object { $_.guid -eq $Expected.guid })
    return ($matches.Count -eq 1 -and $matches[0].hidden -eq $false -and
        $matches[0].commandline -ceq $Expected.commandline)
}

function Test-TerminalShellMenu {
    param([object[]]$Menu, [object[]]$ExpectedProfiles)
    if ($Menu.Count -ne $ExpectedProfiles.Count) { return $false }
    for ($i = 0; $i -lt $ExpectedProfiles.Count; $i++) {
        if ($Menu[$i].type -ne 'profile' -or $Menu[$i].profile -ne $ExpectedProfiles[$i].guid) { return $false }
    }
    return $true
}

function Sync-TerminalShellProfiles {
    param($Settings, [object[]]$ExpectedProfiles)
    if ($Settings -isnot [System.Management.Automation.PSCustomObject] -or
        ($null -ne $Settings.profiles -and $Settings.profiles -isnot [System.Management.Automation.PSCustomObject])) {
        throw "Terminal 配置根节点及 profiles 必须为对象。"
    }
    if ($null -ne $Settings.profiles.list -and $Settings.profiles.list -isnot [array]) {
        throw "Terminal profiles.list 必须为数组。"
    }
    foreach ($expected in $ExpectedProfiles) {
        if (@($Settings.profiles.list | Where-Object { $_.guid -eq $expected.guid }).Count -gt 1) {
            throw "Terminal 受控 Profile GUID 重复: $($expected.guid)，未写入配置。"
        }
    }
    if ($null -eq $Settings.profiles) { Set-OrAddProperty $Settings 'profiles' ([PSCustomObject]@{}) }
    if ($null -eq $Settings.profiles.list) { Set-OrAddProperty $Settings.profiles 'list' @() }
    foreach ($expected in $ExpectedProfiles) {
        $profile = $Settings.profiles.list | Where-Object { $_.guid -eq $expected.guid }
        if ($null -eq $profile) {
            $Settings.profiles.list = @($Settings.profiles.list) + @($expected.PSObject.Copy())
        } else {
            Set-OrAddProperty $profile 'commandline' $expected.commandline
            Set-OrAddProperty $profile 'hidden' $false
            if (-not $profile.icon) { Set-OrAddProperty $profile 'icon' $expected.icon }
        }
    }
    Set-OrAddProperty $Settings 'defaultProfile' $GUID_PWSH
    Set-OrAddProperty $Settings 'newTabMenu' @($ExpectedProfiles | ForEach-Object {
        [PSCustomObject]@{ type = 'profile'; profile = $_.guid }
    })
}

$pwshProfilePath = Join-Path ([Environment]::GetFolderPath("MyDocuments")) "PowerShell\Microsoft.PowerShell_profile.ps1"

$HighValueUserData = @(
    "PowerShell 个人配置文件: $pwshProfilePath",
    "Windows Terminal 偏好设置: $wtSettings"
)

$pwshBlock = @'
# PSReadLine: 前缀回溯与预测；增量保存最新使用，回溯时去重；超过 6 行的多行命令仅保留在当前会话内存。
if (Get-Module -ListAvailable -Name PSReadLine) {
    Set-PSReadLineKeyHandler -Key UpArrow   -Function HistorySearchBackward
    Set-PSReadLineKeyHandler -Key DownArrow -Function HistorySearchForward
    Set-PSReadLineOption -HistoryNoDuplicates -HistorySaveStyle SaveIncrementally
    Set-PSReadLineOption -AddToHistoryHandler {
        param([string]$line)
        $default = [Microsoft.PowerShell.PSConsoleReadLine]::GetDefaultAddToHistoryOption($line)
        if ($default -ne [Microsoft.PowerShell.AddToHistoryOption]::MemoryAndFile) { return $default }
        if (($line -split "`r?`n").Count -gt 6) { return [Microsoft.PowerShell.AddToHistoryOption]::MemoryOnly }
        return $default
    }
    if (-not [Console]::IsOutputRedirected -and ($null -eq $Host.UI.SupportsVirtualTerminal -or $Host.UI.SupportsVirtualTerminal)) {
        Set-PSReadLineOption -PredictionSource History -PredictionViewStyle InlineView
    }
}
'@

$GUID_PWSH   = "{574e775e-4f2a-5b96-ac1e-a2962a402336}"
$GUID_AZURE  = @("{b453ae62-4e3d-5e58-b989-0a998ec441b3}", "{b453ae62-4e3d-5e58-b989-0a998ec441b8}")
$GUID_LEGACY = @("{61c54bbd-c2c6-5271-96e7-009a87ff44bf}", "{0caa0dad-35be-5f56-a8ff-afceeeaa6101}")

# ==============================================================================
# 3. 独立流转分支：对称剥离受控配置 (-Action Uninstall)
# ==============================================================================
if ($Action -eq "Uninstall") {
    Assert-AppStopped

    Write-Host "`n◊ [清洁卸载警示] 即将对称剥离 Windows Terminal 受控配置项与 PowerShell 7 配置文件托管块！" -ForegroundColor Yellow
    Write-Host "∘ 【涉及的托管配置文件清单】:" -ForegroundColor Cyan
    foreach ($d in $HighValueUserData) {
        Write-Host ("   - {0}" -f $d) -ForegroundColor Gray
    }
    Write-Host "∘ 注：保留用户自定义 Profile、配色方案及共享系统字体（卸载后将核验字体并输出手动移除命令）。`n" -ForegroundColor DarkCyan
    $confirm = (Read-Host "确认执行清洁卸载与基线剥离? [y/N]").Trim()
    if ($confirm -notmatch '^(y|yes)$') {
        Write-Host "∅ 用户已取消卸载操作，安全退出。`n" -ForegroundColor DarkGray
        return
    }

    Assert-AppStopped
    Write-Host "`n↦ 正在核验配置并对称剥离受控托管配置块..." -ForegroundColor Yellow

    # 先预检 settings.json 合法性，防止 settings.json 损坏时已先改写 $PROFILE
    $wtJsonUninstall = $null
    $hasWtSettings = Test-Path -LiteralPath $wtSettings -PathType Leaf
    if ($hasWtSettings) {
        $wtJsonUninstall = Read-TerminalSettingsJson -Path $wtSettings
    }

    Remove-ManagedConfigBlock $pwshProfilePath "pwsh-history-search"
    if (Test-ManagedConfigBlock $pwshProfilePath 'pwsh-history-search' $pwshBlock) {
        throw "PowerShell Profile 托管块剥离后回读校验失败: $pwshProfilePath"
    }

    if ($hasWtSettings -and $null -ne $wtJsonUninstall) {
        if ($wtJsonUninstall.profiles -and $wtJsonUninstall.profiles.defaults) {
            $defs = $wtJsonUninstall.profiles.defaults
            foreach ($propName in @("useAcrylic", "acrylicOpacity", "opacity", "startingDirectory", "historySize")) {
                $defs.PSObject.Properties.Remove($propName)
            }
            if ($null -ne $defs.font -and $defs.font.face -ceq "Maple Mono NL NFMono CN") {
                $defs.PSObject.Properties.Remove("font")
            }
        }
        if ($wtJsonUninstall.defaultProfile -eq $GUID_PWSH) {
            $wtJsonUninstall.PSObject.Properties.Remove("defaultProfile")
        }
        if ($null -ne $wtJsonUninstall.newTabMenu -and @($wtJsonUninstall.newTabMenu).Count -eq 1 -and
            $wtJsonUninstall.newTabMenu[0].type -eq 'profile' -and $wtJsonUninstall.newTabMenu[0].profile -eq $GUID_PWSH) {
            $wtJsonUninstall.PSObject.Properties.Remove("newTabMenu")
        }
        if ($wtJsonUninstall.copyOnSelect -eq $true) {
            $wtJsonUninstall.PSObject.Properties.Remove("copyOnSelect")
        }
        if ($wtJsonUninstall.confirmCloseAllTabs -eq $false) {
            $wtJsonUninstall.PSObject.Properties.Remove("confirmCloseAllTabs")
        }
        $verifiedAfter = Write-TerminalSettingsJson -Path $wtSettings -Settings $wtJsonUninstall
        if ($verifiedAfter.defaultProfile -eq $GUID_PWSH) {
            throw "Windows Terminal 配置剥离后回读校验失败: defaultProfile 仍存在。"
        }
        Write-Host "   - 已对称剥离 Windows Terminal 受控默认项并完成写后回读核验。" -ForegroundColor Gray
    }

    # 共享 Maple Mono 字体默认保留，核验物理文件与注册表项后输出精确手动卸载命令
    $fontsDir = Join-Path $env:SystemRoot "Fonts"
    $hklmFonts = Get-ItemProperty -LiteralPath $regHklm -ErrorAction SilentlyContinue
    $fontCmds = [System.Collections.Generic.List[string]]::new()
    foreach ($fileName in $MapleFontSpec.Keys) {
        $regName = $MapleFontSpec[$fileName]
        if ($null -ne $hklmFonts -and $null -ne $hklmFonts.PSObject.Properties[$regName]) {
            $fontCmds.Add("Remove-ItemProperty -LiteralPath '$regHklm' -Name '$regName' -Force")
        }
        $fontPath = Join-Path $fontsDir $fileName
        if (Test-Path -LiteralPath $fontPath -PathType Leaf) {
            $fontCmds.Add("Remove-Item -LiteralPath '$fontPath' -Force")
        }
    }
    if ($fontCmds.Count -gt 0) {
        Write-Information -Tags HumanHandoff -InformationAction Continue -MessageData ("Windows Terminal 受控配置与 Profile 托管块已剥离；共享等宽字体 Maple Mono NL NFMono CN 默认保留。如需彻底移除该字体，请退出相关应用后在管理员 pwsh 手动执行：`n" + ($fontCmds -join "`n"))
    }

    Write-Host "`n✓ [清洁卸载完成] 终端底座受控配置与托管块已对称剥离。`n" -ForegroundColor Green
    return
}

# ==============================================================================
# 4. 阶段 1: 全量只读嗅探与差异呈现 (Plan & Diff)
# ==============================================================================
Write-Host "`n====================================================================" -ForegroundColor Cyan
Write-Host "  应用生命周期管理与基线巡检: $AppName (pwsh 7+)" -ForegroundColor Cyan
Write-Host ("  操作意图: {0} | 授权方式: 交互审查 | Terminal配置: {1}" -f $Action, $wtSettings) -ForegroundColor DarkGray
Write-Host "====================================================================" -ForegroundColor Cyan

$chkList = [System.Collections.Generic.List[PSCustomObject]]::new()
$diffList = [System.Collections.Generic.List[PSCustomObject]]::new()

$expectedShellProfiles = Get-TerminalShellProfiles -PwshPath $pwshExe

$wtJson = $null
$isWtFileReady = Test-Path -LiteralPath $wtSettings -PathType Leaf
$targetStartDir = if (Test-Path -LiteralPath "D:\act" -PathType Container) { "D:\act" } else { $env:USERPROFILE }

$isDefaultPwsh = $false
$isDirMatch = $false
$isAcrylicMatch = $false
$isFontMatch = $false
$isLegacyHidden = $false
$isPwshProfileReady = $false
$isTopPropsMatch = $false

if ($isWtFileReady) {
    try {
        $wtJson = Read-TerminalSettingsJson -Path $wtSettings
        $isDefaultPwsh = ($wtJson.defaultProfile -eq $GUID_PWSH)
        $defaults = $wtJson.profiles.defaults
        if ($defaults) {
            $isDirMatch = ($defaults.startingDirectory -eq $targetStartDir)
            $isAcrylicMatch = ($defaults.useAcrylic -eq $true -and ($defaults.acrylicOpacity -eq 0.85 -or $defaults.opacity -eq 85))
            $isFontMatch = ($null -ne $defaults.font -and $defaults.font.face -eq "Maple Mono NL NFMono CN" -and $defaults.font.size -eq 12)
            $isTopPropsMatch = ($wtJson.copyOnSelect -eq $true -and $wtJson.confirmCloseAllTabs -eq $false -and $defaults.historySize -eq 20000)
        }

        $azureList = @($wtJson.profiles.list | Where-Object { $GUID_AZURE -contains $_.guid -or $_.name -match 'Azure Cloud Shell' })
        $legacyList = @($wtJson.profiles.list | Where-Object { $GUID_LEGACY -contains $_.guid -or $_.name -match 'Windows PowerShell 5|Command Prompt|命令提示符' })
        $allHidden = $true
        foreach ($p in ($azureList + $legacyList)) {
            if ($p.hidden -ne $true) { $allHidden = $false; break }
        }
        $isLegacyHidden = $allHidden

        $isPwshProfileReady = Test-TerminalShellProfile -Profiles @($wtJson.profiles.list) -Expected $expectedShellProfiles[0]
    } catch {
        throw "Windows Terminal 配置文件 [$wtSettings] 存在但读取或解析失败: $($_.Exception.Message)"
    }
}

# 4.1 等宽字体基线
$chkList.Add([PSCustomObject]@{
    状态     = if ($hasMapleFont) { " ✓" } else { " ◊" }
    模块     = "依赖"
    属性     = "等宽字体装配 (Maple Mono NL NFMono CN)"
    实机     = if ($hasMapleFont) { "已安装并注册至系统字体库" } else { "未安装" }
    基线     = "已安装并注册至系统字体库"
})
if (-not $hasMapleFont) {
    $diffList.Add([PSCustomObject]@{
        分层模块 = "依赖"
        受控属性 = "等宽字体装配 (Maple Mono NL NFMono CN)"
        实机状态 = "未安装"
        期望基线 = "已安装并注册至系统字体库"
        Purpose  = "装配工作站标准开源等宽编程字体 Maple Mono NL NFMono CN"
        Impact   = "为 Terminal、代码编辑器与终端应用提供无连字、中英文 1:2 比例等宽与单字符宽度 Nerd Font 图标排版"
    })
}

# 4.2 Terminal 默认 Profile 与配置注册
$isPwshHealthy = ($isDefaultPwsh -and $isPwshProfileReady)
$chkList.Add([PSCustomObject]@{
    状态     = if ($isPwshHealthy) { " ✓" } else { " ◊" }
    模块     = "集成"
    属性     = "默认终端Shell (defaultProfile)"
    实机     = if ($isPwshHealthy) { "PowerShell 7 ($GUID_PWSH)" } else { if ($wtJson) { "$($wtJson.defaultProfile)" } else { "未绑定或文件缺失" } }
    基线     = "PowerShell 7 ($GUID_PWSH)"
})
if (-not $isPwshHealthy) {
    $diffList.Add([PSCustomObject]@{
        分层模块 = "集成"
        受控属性 = "默认终端Shell (defaultProfile)"
        实机状态 = if ($wtJson) { "$($wtJson.defaultProfile)" } else { "缺失" }
        期望基线 = "PowerShell 7 ($GUID_PWSH)"
        Purpose  = "在 Windows Terminal 注册并绑定 PowerShell 7 (pwsh) 为默认会话"
        Impact   = "每次点击打开终端默认直接进入现代 pwsh 会话，避免启动旧版 Windows PowerShell 5.1"
    })
}

$isMenuMatch = Test-TerminalShellMenu -Menu @($wtJson.newTabMenu) -ExpectedProfiles $expectedShellProfiles
$menuNames = $expectedShellProfiles.name -join ', '
$chkList.Add([PSCustomObject]@{
    状态     = if ($isMenuMatch) { " ✓" } else { " ◊" }
    模块     = "集成"
    属性     = "新建标签页菜单 (newTabMenu)"
    实机     = if ($isMenuMatch) { $menuNames } else { "缺失或入口偏离" }
    基线     = $menuNames
})
if (-not $isMenuMatch) {
    $diffList.Add([PSCustomObject]@{
        分层模块 = "集成"; 受控属性 = "新建标签页菜单 (newTabMenu)"
        实机状态 = "缺失或入口偏离"; 期望基线 = $menuNames
        Purpose = "菜单仅引用已探测到的受控 Shell Profile"
        Impact = "替换受控新建菜单，不删除菜单外的个人 Profile；缺失的可选 Shell 不生成菜单入口"
    })
}

# 4.3 Terminal 渲染字体与视效细项
$chkList.Add([PSCustomObject]@{
    状态     = if ($isFontMatch) { " ✓" } else { " ◊" }
    模块     = "配置"
    属性     = "终端渲染字体 (defaults.font.face)"
    实机     = if ($wtJson -and $wtJson.profiles.defaults -and $wtJson.profiles.defaults.font -and $wtJson.profiles.defaults.font.face) { "$($wtJson.profiles.defaults.font.face)" } else { "<未配置>" }
    基线     = "Maple Mono NL NFMono CN"
})
if (-not $isFontMatch) {
    $diffList.Add([PSCustomObject]@{
        分层模块 = "配置"
        受控属性 = "终端渲染字体 (defaults.font.face)"
        实机状态 = if ($wtJson -and $wtJson.profiles.defaults -and $wtJson.profiles.defaults.font -and $wtJson.profiles.defaults.font.face) { "$($wtJson.profiles.defaults.font.face)" } else { "<未配置>" }
        期望基线 = "Maple Mono NL NFMono CN"
        Purpose  = "将 Windows Terminal 默认渲染字体锁定为 Maple Mono NL NFMono CN"
        Impact   = "提供清晰高辨识度的中英文等宽与单字符宽度 Nerd Font 图标排版"
    })
}

# 4.3 Terminal 起始目录与视效细项
$chkList.Add([PSCustomObject]@{
    状态     = if ($isDirMatch) { " ✓" } else { " ◊" }
    模块     = "配置"
    属性     = "默认起始目录 (defaults.startingDirectory)"
    实机     = if ($wtJson -and $wtJson.profiles.defaults -and $wtJson.profiles.defaults.startingDirectory) { "$($wtJson.profiles.defaults.startingDirectory)" } else { "<未配置>" }
    基线     = "$targetStartDir"
})
if (-not $isDirMatch) {
    $diffList.Add([PSCustomObject]@{
        分层模块 = "配置"
        受控属性 = "默认起始目录 (defaults.startingDirectory)"
        实机状态 = if ($wtJson -and $wtJson.profiles.defaults -and $wtJson.profiles.defaults.startingDirectory) { "$($wtJson.profiles.defaults.startingDirectory)" } else { "<未配置>" }
        期望基线 = "$targetStartDir"
        Purpose  = "自适应将终端默认工作目录锚定至工作区 ($targetStartDir)"
        Impact   = "打开终端无需手动 cd 切换路径，直接聚焦活跃工程"
    })
}

$chkList.Add([PSCustomObject]@{
    状态     = if ($isAcrylicMatch) { " ✓" } else { " ◊" }
    模块     = "配置"
    属性     = "亚克力磨砂效果 (useAcrylic / 0.85)"
    实机     = if ($isAcrylicMatch) { "Acrylic=True (0.85)" } else { "未配置/已关闭" }
    基线     = "Acrylic=True (0.85)"
})
if (-not $isAcrylicMatch) {
    $diffList.Add([PSCustomObject]@{
        分层模块 = "配置"
        受控属性 = "亚克力磨砂效果 (useAcrylic / 0.85)"
        实机状态 = if ($wtJson -and $wtJson.profiles.defaults) { "useAcrylic=$($wtJson.profiles.defaults.useAcrylic)" } else { "<未配置>" }
        期望基线 = "Acrylic=True (0.85)"
        Purpose  = "开启 Terminal 窗口亚克力磨砂半透明背景 (0.85)"
        Impact   = "提升现代桌面美感与背景视效通透度"
    })
}

# 4.4 旧版与云端干扰项净化
$chkList.Add([PSCustomObject]@{
    状态     = if ($isLegacyHidden) { " ✓" } else { " ◊" }
    模块     = "配置"
    属性     = "旧版与云端干扰项隐藏 (Azure/CMD/PS5.1)"
    实机     = if ($isLegacyHidden) { "全部 hidden=true" } else { "存在未隐藏项" }
    基线     = "全部 hidden=true"
})
if (-not $isLegacyHidden) {
    $diffList.Add([PSCustomObject]@{
        分层模块 = "配置"
        受控属性 = "旧版与云端干扰项隐藏 (Azure/CMD/PS5.1)"
        实机状态 = "存在未隐藏项"
        期望基线 = "全部 hidden=true"
        Purpose  = "在终端新建下拉菜单中隐藏 Azure Cloud Shell、旧版 CMD 与 PS 5.1"
        Impact   = "下拉菜单极简纯净，仅保留生产力现代 Shell"
    })
}

$chkList.Add([PSCustomObject]@{
    状态     = if ($isTopPropsMatch) { " ✓" } else { " ◊" }
    模块     = "配置"
    属性     = "终端交互与缓冲偏好 (copyOnSelect / confirmCloseAllTabs / historySize)"
    实机     = if ($isTopPropsMatch) { "copyOnSelect=True, confirmCloseAllTabs=False, historySize=20000" } else { "存在未对齐项" }
    基线     = "copyOnSelect=True, confirmCloseAllTabs=False, historySize=20000"
})
if (-not $isTopPropsMatch) {
    $diffList.Add([PSCustomObject]@{
        分层模块 = "配置"
        受控属性 = "终端交互与缓冲偏好 (copyOnSelect / confirmCloseAllTabs / historySize)"
        实机状态 = "存在未对齐项"
        期望基线 = "copyOnSelect=True, confirmCloseAllTabs=False, historySize=20000"
        Purpose  = "启用划词自动复制、关闭多标签关闭弹窗并将历史缓冲扩展至 20000 行"
        Impact   = "对齐 Terminal 顶层与默认滚动缓冲行为，不改动用户自定义配色或快捷键"
    })
}

# 4.5 PowerShell 7 前缀历史检索托管块
$pwshHasBlock = Test-ManagedConfigBlock $pwshProfilePath 'pwsh-history-search' $pwshBlock
$chkList.Add([PSCustomObject]@{
    状态     = if ($pwshHasBlock) { " ✓" } else { " ◊" }
    模块     = "配置"
    属性     = "PowerShell 7 PSReadLine 历史回溯"
    实机     = if ($pwshHasBlock) { "托管块匹配 ($pwshProfilePath)" } else { "托管块缺失或偏离" }
    基线     = "托管块匹配 ($pwshProfilePath)"
})
if (-not $pwshHasBlock) {
    $diffList.Add([PSCustomObject]@{
        分层模块 = "配置"
        受控属性 = "PowerShell 7 PSReadLine 历史回溯"
        实机状态 = "托管块缺失或偏离"
        期望基线 = "托管块匹配 ($pwshProfilePath)"
        Purpose  = "固化 PSReadLine 前缀回溯、回溯去重、增量保存、超过 6 行多行仅内存保留与行内预测"
        Impact   = "重开 pwsh 后生效；重复命令回溯时优先显示最近一次，不改写已有历史"
    })
}

Write-Host "`n↦ [巡检看板] Windows Terminal 与 PowerShell 7 基线审计清单:" -ForegroundColor Cyan
$chkList | Select-Object 状态, 模块, 属性, 实机, 基线 | Format-Table -AutoSize | Out-String | Write-Host

if ($Action -eq "Check") {
    if ($diffList.Count -eq 0) {
        Write-Host "✓ [状态合规] Windows Terminal 与 Shell 配置均与工程基线完全一致，无需调整。`n" -ForegroundColor Green
    } else {
        Write-Host ("◊ 共发现 {0} 项基线偏离。执行默认模式 (-Action Sync) 即可自动对齐。`n" -f $diffList.Count) -ForegroundColor Yellow
    }
    return
}

if ($diffList.Count -eq 0 -and $isTopPropsMatch -and -not $Force) {
    Write-Host "✓ [状态合规] 所有受控属性与策略均已符合工程基线，无需执行写入变更。`n" -ForegroundColor Green
    return
}

if ($diffList.Count -gt 0) {
    Write-Host "`n↦ [差异清单] 检测到以下受控属性偏离工程基线:" -ForegroundColor Cyan
    $diffList | Format-Table -AutoSize | Out-String | Write-Host
}

# ==============================================================================
# 5. 阶段 2: 审查门禁与并发安全 (Gate - Shift-Left: 目的与影响结构化直出)
# ==============================================================================
Assert-AppStopped

Write-Host "`n↦ [改动意图与技术边界审查 (Gate)]" -ForegroundColor Cyan
Write-Host "   本次即将对齐以下偏离项，请逐项评估改动 [目的] 与 [影响]:" -ForegroundColor Gray
$idx = 1
foreach ($p in $diffList) {
    Write-Host ("`n   [{0}] {1}" -f $idx, $p.受控属性) -ForegroundColor Yellow
    Write-Host ("       - 当前实机值: {0}  ==>  期望基线值: {1}" -f $p.实机状态, $p.期望基线) -ForegroundColor DarkGray
    Write-Host ("       - [目的] {0}" -f $p.Purpose) -ForegroundColor White
    Write-Host ("       - [影响] {0}" -f $p.Impact) -ForegroundColor Gray
    $idx++
}

$gateChoice = (Read-Host "`n确认应用上述工程基线配置? [Y] 确认执行 / [Q] 退出 (默认 Y)").Trim()
if ($gateChoice -notin @('', 'Y', 'y', 'YES', 'yes', 'Q', 'q', 'QUIT', 'quit', 'N', 'n', 'NO', 'no')) {
    throw '无效授权输入；未执行本模块写入。'
}
if ($gateChoice -match '^(q|quit|n|no)$') {
    Write-Host "∅ 用户取消操作，安全退出。`n" -ForegroundColor DarkGray
    return
}

# ==============================================================================
# 6. 阶段 3: 按片幂等单向原子落盘 (Apply)
# ==============================================================================
Assert-AppStopped

$needFontSync = (-not $hasMapleFont) -or $Force
$needWtSettingsSync = $Force -or (-not ($isWtFileReady -and $isPwshHealthy -and $isMenuMatch -and $isFontMatch -and $isDirMatch -and $isAcrylicMatch -and $isLegacyHidden -and $isTopPropsMatch))
$needPwshProfileSync = (-not $pwshHasBlock) -or $Force

# 6.1 装配等宽字体 (四字重严格终态核验，绝不盲置 $hasMapleFont)
if ($needFontSync) {
    Install-MapleFontKit
    $hasMapleFont = (& $testFontInstalled)
    if (-not $hasMapleFont) {
        throw "Maple Mono NL NFMono CN 字体安装后终态验证未通过，已阻断后续配置写入。"
    }
}

# 6.2 仅在 settings.json 存在偏离或 -Force 时对齐并原子写回读校验
if ($needWtSettingsSync) {
    Assert-AppStopped
    Write-Host "`n↦ 正在单向对齐 Windows Terminal 工程基线策略..." -ForegroundColor Cyan
    if (Test-Path -LiteralPath $wtSettings -PathType Leaf) {
        $jsonObj = Read-TerminalSettingsJson -Path $wtSettings
    } else {
        $jsonObj = [PSCustomObject]@{ '$schema' = 'https://aka.ms/terminal-profiles-schema' }
    }
    Sync-TerminalShellProfiles -Settings $jsonObj -ExpectedProfiles $expectedShellProfiles

    # 顶层全局设置
    Set-OrAddProperty $jsonObj "copyOnSelect" $true
    Set-OrAddProperty $jsonObj "confirmCloseAllTabs" $false

    # defaults 全局外观设置
    if (-not $jsonObj.profiles.defaults) {
        $jsonObj.profiles | Add-Member -MemberType NoteProperty -Name "defaults" -Value ([PSCustomObject]@{}) -Force
    }
    $def = $jsonObj.profiles.defaults
    Set-OrAddProperty $def "startingDirectory" $targetStartDir
    Set-OrAddProperty $def "useAcrylic" $true
    Set-OrAddProperty $def "acrylicOpacity" 0.85
    Set-OrAddProperty $def "opacity" 85
    Set-OrAddProperty $def "historySize" 20000

    if ($hasMapleFont) {
        if (-not $def.font) {
            $def | Add-Member -MemberType NoteProperty -Name "font" -Value ([PSCustomObject]@{}) -Force
        }
        Set-OrAddProperty $def.font "face" "Maple Mono NL NFMono CN"
        Set-OrAddProperty $def.font "size" 12
    }

    # 隐藏旧版与云端干扰项；Shell 创建不依赖既有列表非空。
    foreach ($p in $jsonObj.profiles.list) {
        if ($GUID_AZURE -contains $p.guid -or $p.name -match 'Azure Cloud Shell') {
            Set-OrAddProperty $p "hidden" $true
        }
        if ($GUID_LEGACY -contains $p.guid -or $p.name -match 'Windows PowerShell 5|Command Prompt|命令提示符') {
            Set-OrAddProperty $p "hidden" $true
        }
    }

    $verifiedWt = Write-TerminalSettingsJson -Path $wtSettings -Settings $jsonObj
    if ($verifiedWt.defaultProfile -ne $GUID_PWSH -or $verifiedWt.profiles.defaults.startingDirectory -ne $targetStartDir) {
        throw "Windows Terminal 配置写后回读校验失败: $wtSettings"
    }
    Write-Host "✓ Windows Terminal 策略已原子写入并回读核验: $wtSettings" -ForegroundColor Green
}

# 6.3 仅在 $PROFILE 托管块存在偏离或 -Force 时写入并回读校验
if ($needPwshProfileSync) {
    Write-Host "↦ 正在注入 PowerShell 7 前缀历史智能检索与行内预测基线..." -ForegroundColor Cyan
    Update-ManagedConfigFile -FilePath $pwshProfilePath -BlockTag 'pwsh-history-search' -BlockContent $pwshBlock
    if (-not (Test-ManagedConfigBlock $pwshProfilePath 'pwsh-history-search' $pwshBlock)) {
        throw "PowerShell Profile 托管块写后回读不匹配: $pwshProfilePath"
    }
    Write-Host "✓ PowerShell 7 历史检索体验基线对齐完毕。" -ForegroundColor Green
}

# ==============================================================================
# 7. 阶段 4: 尾部简报与动态真待办 (Report)
# ==============================================================================
Write-Host "`n====================================================================" -ForegroundColor Green
Write-Host "  ✓ [$AppName] 基线配置已全部闭环自愈！" -ForegroundColor Green
Write-Host "====================================================================" -ForegroundColor Green
Write-Host "   - 默认终端: PowerShell 7 ($GUID_PWSH)" -ForegroundColor Gray
Write-Host "   - 启动目录: $targetStartDir (Acrylic 0.85 磨砂开启)" -ForegroundColor Gray
Write-Host "   - 渲染字体: Maple Mono NL NFMono CN (12pt)" -ForegroundColor Gray
Write-Host "   - 体验统一: pwsh 已固化 PSReadLine 前缀历史智能检索、超过 6 行多行仅内存保留与行内预测" -ForegroundColor Gray

return
