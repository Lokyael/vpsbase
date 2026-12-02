#requires -Version 7.0
<#
.SYNOPSIS
    天翼云盘客户端
.DESCRIPTION
    通过官方直链或 -InstallerPath 校验签名与 7z t 后于暂存目录验核并纯净解包至 D:\prog\ecloud，
    原厂同构登记 HKLM 索引与 uninst.exe 卸载项，压制跨视图自启与同步盘 CLSID 并收敛入站阻断规则。
    Check 只读；Sync 与 Uninstall 运行中阻断不强杀。
.PARAMETER Action
    操作模式：Sync（默认）、Check、Uninstall。
.PARAMETER InstallerPath
    可选，指定本地官方离线安装包路径（不存在直接报错）。
#>

[CmdletBinding()]
param(
    [ValidateSet("Sync", "Check", "Uninstall")]
    [string]$Action = "Sync",

    [string]$InstallerPath
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

# ==============================================================================
# 1. 运行时环境硬门禁与权限安全防御
# ==============================================================================

if ($Action -ne "Check") {
    $desktopUser = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    if ([string]::IsNullOrWhiteSpace($desktopUser) -or $desktopUser -ine $currentUser) {
        throw "【跨账号提权阻断】当前终端运行身份 [$currentUser] 与桌面登录用户 [$desktopUser] 不一致或桌面会话身份无法确认；请直接在桌面登录用户会话中运行。"
    }
}

$console = Join-Path $PSScriptRoot "..\_shared\_console.ps1"
if (-not (Test-Path $console)) {
    throw "未在应用域定位到核心终端交互组件: _console.ps1，请确保仓库完整性！"
}

$aria2 = Join-Path $PSScriptRoot "..\_shared\_aria2.ps1"
if (-not (Test-Path $aria2)) {
    throw "未在应用域定位到核心下载引擎: _aria2.ps1，请确保仓库完整性！"
}

$firewall = Join-Path $PSScriptRoot "..\_shared\_firewall.ps1"
if (-not (Test-Path $firewall)) {
    throw "未在应用域定位到核心防火墙工具: _firewall.ps1，请确保仓库完整性！"
}

# ==============================================================================
# 2. 应用元数据与部署基准路径锁定 (Golden Baseline Paths)
# ==============================================================================
$AppName      = "天翼云盘客户端"
$ProcessNames = @("eCloud", "ecloudUMountDisk", "eCloudUDiskLauncher")

$InstallDir   = "D:\prog\ecloud"
$AppExe       = Join-Path $InstallDir "eCloud.exe"

$startMenuDir = [Environment]::GetFolderPath("Programs")
$startMenuLnk = Join-Path $startMenuDir "天翼云盘.lnk"

# 跨视图注册表路径定义 (涵盖 HKCU、原生 64 位 HKLM 与 32 位 WOW6432Node)
$runKeyCandidatePaths = @(
    "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run",
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run"
)
$runKeyName = "ecloud"

# 核心原厂注册表定位项 (与官方安装器 100% 同构)
$hklmAppKey = "HKLM:\SOFTWARE\WOW6432Node\ecloud"
$officialUninstallKey = "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\天翼云盘"

$uninstallRegCandidates = @(
    "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\天翼云盘",
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\天翼云盘",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\天翼云盘",
    "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ecloud",
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\ecloud",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\ecloud"
)

$syncDiskNamespacePaths = @(
    "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace",
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace"
)

# 防火墙安全入站阻断规则规格 (全网段入站阻断，消除弹窗与端口暴露面)
$fwRules = @(
    @{ Name = "eCloud-Client-Block-In-TCP"; Program = $AppExe; Protocol = "TCP"; Desc = "天翼云盘客户端 TCP 入站阻断" },
    @{ Name = "eCloud-Client-Block-In-UDP"; Program = $AppExe; Protocol = "UDP"; Desc = "天翼云盘客户端 UDP 入站阻断" }
)

function Get-AppFirewallState {
    param([hashtable]$Spec)
    & $firewall -Task GetState -Spec $Spec
}

function Sync-AppFirewallRules {
    param([object[]]$Specs)
    & $firewall -Task SyncRules -Specs $Specs
}

$HighValueUserData = @(
    "$env:LOCALAPPDATA\ecloud (本地易失缓存与索引数据，随卸载清理；%APPDATA%\ecloud 默认保留)"
)

function Compare-VersionAligned {
    param(
        [string]$LocalVer,
        [string]$TargetVer
    )
    if ([string]::IsNullOrWhiteSpace($LocalVer) -or [string]::IsNullOrWhiteSpace($TargetVer)) {
        return $false
    }
    if ($LocalVer -eq $TargetVer) { return $true }

    $locClean = ($LocalVer -split '\s+')[0].Trim()
    $tgtClean = ($TargetVer -split '\s+')[0].Trim()

    $vLoc = $null; $vTgt = $null
    if ([version]::TryParse($locClean, [ref]$vLoc) -and [version]::TryParse($tgtClean, [ref]$vTgt)) {
        return ($vLoc -ge $vTgt)
    }

    $locParts = $locClean.Split('.')
    $tgtParts = $tgtClean.Split('.')

    # 若云端基准为 3 段 (如 7.2.4)，本地主干前 3 段匹配即判定对齐 (兼容本地私有构建位 .0、.1 等)
    if ($tgtParts.Length -eq 3 -and $locParts.Length -ge 3) {
        if ($locParts[0] -eq $tgtParts[0] -and $locParts[1] -eq $tgtParts[1] -and $locParts[2] -eq $tgtParts[2]) {
            return $true
        }
    }

    # 逐位数值比对：本地大于等于目标即判定为已对齐或更新
    $maxLen = [Math]::Max($locParts.Length, $tgtParts.Length)
    for ($i = 0; $i -lt $maxLen; $i++) {
        $p1 = if ($i -lt $locParts.Length) { [int]($locParts[$i] -replace '\D') } else { 0 }
        $p2 = if ($i -lt $tgtParts.Length) { [int]($tgtParts[$i] -replace '\D') } else { 0 }
        if ($p1 -gt $p2) { return $true }
        if ($p1 -lt $p2) { return $false }
    }
    return $true
}

function Save-ShortcutUnicode {
    param(
        [Parameter(Mandatory = $true)][string]$LnkPath,
        [Parameter(Mandatory = $true)][string]$TargetPath,
        [string]$WorkingDir,
        [string]$Description,
        [string]$IconLocation
    )
    $dir = Split-Path -Path $LnkPath -Parent
    Ensure-Dir $dir
    $tempName = "_temp_$([Guid]::NewGuid().ToString('N')).lnk"
    $tempLnk = Join-Path $dir $tempName

    try {
        $wsh = New-Object -ComObject WScript.Shell
        $sc = $wsh.CreateShortcut($tempLnk)
        $sc.TargetPath = $TargetPath
        if ($WorkingDir) { $sc.WorkingDirectory = $WorkingDir }
        if ($Description) { $sc.Description = $Description }
        if ($IconLocation) { $sc.IconLocation = $IconLocation }
        $sc.Save()

        Move-Item -LiteralPath $tempLnk -Destination $LnkPath -Force
    } finally {
        if (Test-Path -LiteralPath $tempLnk) {
            Remove-Item -LiteralPath $tempLnk -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-ShortcutTargetUnicode {
    param([string]$LnkPath)
    if (-not (Test-Path $LnkPath)) { return $null }
    try {
        $dir = Split-Path -Path $LnkPath -Parent
        $leaf = Split-Path -Path $LnkPath -Leaf
        $shell = New-Object -ComObject Shell.Application
        $folder = $shell.NameSpace($dir)
        $item = $folder.ParseName($leaf)
        if ($item -and $item.GetLink) {
            return $item.GetLink.Target.Path
        }
    } catch { }
    return $null
}

function Ensure-Dir {
    param([string]$Path)
    if (-not (Test-Path $Path)) { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
}

function Ensure-RegKey {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force -ErrorAction SilentlyContinue | Out-Null }
}

function Get-Cloud189LatestInfo {
    param([switch]$ThrowOnFailure)

    $apiUrl = "https://cloud.189.cn/api/portal/getClientByType.action?clientType=TELEPC"
    try {
        $resp = Invoke-RestMethod -Uri $apiUrl -TimeoutSec 15 -ErrorAction Stop
        if ($resp -and $resp.res_code -eq 0 -and $resp.clientVO) {
            $ver = [string]$resp.clientVO.clientVersion
            $dlUrl = [string]$resp.clientVO.downloadUrl
            if ($dlUrl.StartsWith("//")) { $dlUrl = "https:" + $dlUrl }
            return @{
                Version     = $ver
                DownloadUrl = $dlUrl
                Size        = [long]$resp.clientVO.size
            }
        }
        throw "API 响应格式异常，未包含有效 clientVO 数据"
    } catch {
        if ($ThrowOnFailure) {
            throw "从天翼云盘官方 API 获取版本信息失败: $_"
        }
    }
    return $null
}

function Invoke-DownloadFile {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$OutFile,
        [string]$Description = "文件",
        [long]$MinBytes = 1024,
        [int]$TimeoutSec = 300
    )

    & $aria2 -Url $Url -OutFile $OutFile -Description $Description -MinBytes $MinBytes -TimeoutSec $TimeoutSec
}

function Get-SyncDiskNamespaceEntries {
    $paths = if ($null -ne (Get-Variable -Name 'syncDiskNamespacePaths' -Scope 1 -ErrorAction SilentlyContinue)) {
        $syncDiskNamespacePaths
    } elseif ($null -ne (Get-Variable -Name 'syncDiskNamespacePaths' -Scope Script -ErrorAction SilentlyContinue)) {
        $script:syncDiskNamespacePaths
    } else {
        @(
            "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace",
            "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace",
            "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace"
        )
    }
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($nsPath in $paths) {
        if (Test-Path -LiteralPath $nsPath) {
            $subKeys = Get-ChildItem -LiteralPath $nsPath -ErrorAction SilentlyContinue
            foreach ($k in $subKeys) {
                try {
                    $item = Get-Item -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
                    $val = if ($null -ne $item) {
                        if ($item -is [Microsoft.Win32.RegistryKey]) {
                            [string]$item.GetValue('')
                        } elseif ($item.PSObject.Properties['(default)']) {
                            [string]$item.'(default)'
                        } else { '' }
                    } else { '' }
                    if ($val -match "天翼云盘|ecloud") {
                        $found.Add($k.PSChildName)
                    }
                } catch { }
            }
        }
    }
    return ,$found.ToArray()
}

function Clean-SyncDiskNamespace {
    $paths = if ($null -ne (Get-Variable -Name 'syncDiskNamespacePaths' -Scope 1 -ErrorAction SilentlyContinue)) {
        $syncDiskNamespacePaths
    } elseif ($null -ne (Get-Variable -Name 'syncDiskNamespacePaths' -Scope Script -ErrorAction SilentlyContinue)) {
        $script:syncDiskNamespacePaths
    } else {
        @(
            "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace",
            "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace",
            "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Explorer\MyComputer\NameSpace"
        )
    }
    foreach ($nsPath in $paths) {
        if (Test-Path -LiteralPath $nsPath) {
            $subKeys = @(Get-ChildItem -LiteralPath $nsPath -ErrorAction Stop)
            foreach ($k in $subKeys) {
                $item = Get-Item -LiteralPath $k.PSPath -ErrorAction Stop
                $val = if ($null -ne $item) {
                    if ($item -is [Microsoft.Win32.RegistryKey]) {
                        [string]$item.GetValue('')
                    } elseif ($item.PSObject.Properties['(default)']) {
                        [string]$item.'(default)'
                    } else { '' }
                } else { '' }
                if ($val -match "天翼云盘|ecloud") {
                    Remove-Item -LiteralPath $k.PSPath -Recurse -Force -ErrorAction Stop
                }
            }
        }
    }
}

function Test-ValidPeFile {
    param([string]$FilePath)
    if ([string]::IsNullOrWhiteSpace($FilePath) -or -not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return $false }
    try {
        $item = Get-Item -LiteralPath $FilePath -ErrorAction Stop
        if ($item.Length -lt 2048) { return $false }
        $fs = [System.IO.File]::OpenRead($FilePath)
        try {
            $reader = [System.IO.BinaryReader]::new($fs)
            if ($reader.ReadUInt16() -ne 0x5A4D) { return $false }
            $fs.Seek(0x3C, [System.IO.SeekOrigin]::Begin) | Out-Null
            $peOffset = $reader.ReadInt32()
            if ($peOffset -le 0 -or $peOffset -ge ($item.Length - 24)) { return $false }
            $fs.Seek($peOffset, [System.IO.SeekOrigin]::Begin) | Out-Null
            return ($reader.ReadUInt32() -eq 0x00004550)
        } finally {
            $fs.Dispose()
        }
    } catch { return $false }
}

function Remove-EmptyDirectoryTree {
    param([Parameter(Mandatory = $true)][string]$RootDir)
    if (-not (Test-Path -LiteralPath $RootDir)) { return $true }
    $rootItem = Get-Item -LiteralPath $RootDir -Force -ErrorAction Stop
    if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw "目录为重解析点，拒绝清理: $RootDir"
    }
    if (-not $rootItem.PSIsContainer) { return $false }

    $children = @(Get-ChildItem -LiteralPath $RootDir -Force -ErrorAction Stop)
    $allRemoved = $true
    foreach ($child in $children) {
        if ($child.PSIsContainer -and -not ($child.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            if (-not (Remove-EmptyDirectoryTree -RootDir $child.FullName)) {
                $allRemoved = $false
            }
        } else {
            $allRemoved = $false
        }
    }
    if ($allRemoved -and @(Get-ChildItem -LiteralPath $RootDir -Force -ErrorAction Stop).Count -eq 0) {
        Remove-Item -LiteralPath $RootDir -Force -ErrorAction Stop
        return $true
    }
    return $false
}

function Get-ECloudUninstallRegistration {
    $candidates = if ($null -ne (Get-Variable -Name 'uninstallRegCandidates' -Scope 1 -ErrorAction SilentlyContinue)) {
        $uninstallRegCandidates
    } elseif ($null -ne (Get-Variable -Name 'uninstallRegCandidates' -Scope Script -ErrorAction SilentlyContinue)) {
        $script:uninstallRegCandidates
    } else {
        @(
            "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\天翼云盘",
            "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\天翼云盘",
            "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\天翼云盘",
            "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ecloud",
            "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\ecloud",
            "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\ecloud"
        )
    }
    $results = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($path in $candidates) {
        if (Test-Path -LiteralPath $path) {
            $item = Get-ItemProperty -Path $path -ErrorAction SilentlyContinue
            if ($null -ne $item) {
                $uninstStr = if ($item.PSObject.Properties['UninstallString']) { [string]$item.UninstallString } else { '' }
                $dispName  = if ($item.PSObject.Properties['DisplayName']) { [string]$item.DisplayName } else { '' }
                $dispVer   = if ($item.PSObject.Properties['DisplayVersion']) { [string]$item.DisplayVersion } else { '' }
                $loc       = if ($item.PSObject.Properties['InstallLocation']) { [string]$item.InstallLocation } else { '' }
                $isSelfRef = ($uninstStr -like '*ecloud.ps1*')
                $results.Add([pscustomobject]@{
                    Path              = $path
                    DisplayName       = $dispName
                    DisplayVersion    = $dispVer
                    UninstallString   = $uninstStr
                    InstallLocation   = $loc
                    IsSelfReferencing = $isSelfRef
                })
            }
        }
    }
    return $results.ToArray()
}

function Remove-SelfReferencingUninstall {
    $registrations = Get-ECloudUninstallRegistration
    foreach ($reg in $registrations) {
        if ($reg.IsSelfReferencing) {
            Write-Host "   - 正在清除残留的自指向卸载注册表项 ($($reg.Path))..." -ForegroundColor DarkGray
            Remove-Item -LiteralPath $reg.Path -Recurse -Force -ErrorAction Stop
        }
    }
}

# ==============================================================================
# 3. 独立流转分支：清洁卸载 (-Action Uninstall)
# ==============================================================================
if ($Action -eq "Uninstall") {
    # 1. 运行态并发防覆写硬门禁（确认前与执行前双检）
    if (Get-Process -ErrorAction Stop | Where-Object ProcessName -in $ProcessNames) {
        throw '天翼云盘仍在运行，请结束传输并退出应用后重新执行卸载。'
    }

    $uninstExe = Join-Path $InstallDir "uninst.exe"
    $hasExeBefore = Test-Path -LiteralPath $AppExe -PathType Leaf
    $hasUninstBefore = Test-Path -LiteralPath $uninstExe -PathType Leaf
    if ($hasExeBefore -and -not $hasUninstBefore) {
        throw "检测到天翼云盘本体 ($AppExe) 存在但原厂卸载核心 ($uninstExe) 缺失；已阻断卸载，请先通过 Sync 修复安装。"
    }

    $proceed = & $console -Task ConfirmUninstall -AppName $AppName -UserDataList $HighValueUserData
    if (-not $proceed) {
        Write-Host "∅ 用户已取消卸载操作，安全退出。`n" -ForegroundColor DarkGray
        return
    }

    Write-Host "`n↦ [清洁卸载模式] 正在调用官方卸载器并清理天翼云盘受控基线..." -ForegroundColor Yellow

    if (Get-Process -ErrorAction Stop | Where-Object ProcessName -in $ProcessNames) {
        throw '天翼云盘仍在运行，请结束传输并退出应用后重新执行卸载。'
    }

    # 2. 原生卸载器调用与终态独立核验 (先原厂退役，再清理残留)
    if (Test-Path -LiteralPath $uninstExe -PathType Leaf) {
        Write-Host "↦ 正在调用官方原生卸载核心 (uninst.exe /S)..." -ForegroundColor Cyan
        $cleanDir = $InstallDir.TrimEnd('\')
        $uninstArgs = @("/S", "_?=$cleanDir")
        $p = Start-Process -FilePath $uninstExe -ArgumentList $uninstArgs -PassThru -ErrorAction Stop
        try {
            if (-not $p.WaitForExit(60000)) {
                throw '天翼云盘官方卸载器执行超过 60 秒未退出；请排查卸载器界面或重试。'
            }
            if ($p.ExitCode -ne 0) {
                throw "天翼云盘官方卸载器异常退出 (退出代码 $($p.ExitCode))；未清理声明残留。"
            }
        } finally {
            if ($null -ne $p) { $p.Dispose() }
        }
    }

    # 3. 独立核验本体是否已完全退出与退役 (含 NSIS 异步解除轮询)
    $retries = 0
    while ($retries -lt 20 -and (Test-Path -LiteralPath $AppExe)) {
        Start-Sleep -Milliseconds 500
        $retries++
    }
    if (Test-Path -LiteralPath $AppExe) {
        throw '天翼云盘卸载命令已执行，但核心文件仍存在；请排查卸载状态。'
    }

    $cleanupErrors = [System.Collections.Generic.List[string]]::new()

    # 4. 清除残留的自指向卸载项，防止 BCU 递归调用
    try { Remove-SelfReferencingUninstall } catch { $cleanupErrors.Add("清理自指向卸载项失败: $($_.Exception.Message)") }

    # 5. 注销开始菜单快捷方式与公共图标残留
    if (Test-Path -LiteralPath $startMenuLnk) {
        try {
            Remove-Item -LiteralPath $startMenuLnk -Force -ErrorAction Stop
            Write-Host "✓ 已移除开始菜单快捷方式。" -ForegroundColor Green
        } catch { $cleanupErrors.Add("移除开始菜单快捷方式失败: $($_.Exception.Message)") }
    }
    $publicDesktopLnk = 'C:\Users\Public\Desktop\天翼云盘.lnk'
    if (Test-Path -LiteralPath $publicDesktopLnk) {
        try { Remove-Item -LiteralPath $publicDesktopLnk -Force -ErrorAction Stop }
        catch { $cleanupErrors.Add("移除公用桌面快捷方式失败: $($_.Exception.Message)") }
    }
    $commonProgramsDir = "$([Environment]::GetFolderPath('CommonPrograms'))\天翼云盘"
    if (Test-Path -LiteralPath $commonProgramsDir) {
        try { Remove-Item -LiteralPath $commonProgramsDir -Recurse -Force -ErrorAction Stop }
        catch { $cleanupErrors.Add("移除公共程序菜单目录失败: $($_.Exception.Message)") }
    }

    # 6. 跨视图清除开机自启动项
    foreach ($rPath in $runKeyCandidatePaths) {
        if (Get-ItemProperty -LiteralPath $rPath -Name $runKeyName -ErrorAction SilentlyContinue) {
            try {
                Remove-ItemProperty -LiteralPath $rPath -Name $runKeyName -Force -ErrorAction Stop
                Write-Host "✓ 已清除开机自启项 ($rPath)。" -ForegroundColor Green
            } catch { $cleanupErrors.Add("清除开机自启项 [$rPath] 失败: $($_.Exception.Message)") }
        }
    }

    # 7. 清理核心原厂注册表项与卸载登记项
    if (Test-Path -LiteralPath $hklmAppKey) {
        try {
            Remove-Item -LiteralPath $hklmAppKey -Recurse -Force -ErrorAction Stop
            Write-Host "✓ 已注销核心原厂定位项 ($hklmAppKey)。" -ForegroundColor Green
        } catch { $cleanupErrors.Add("注销原厂定位项 [$hklmAppKey] 失败: $($_.Exception.Message)") }
    }
    foreach ($path in $uninstallRegCandidates) {
        if (Test-Path -LiteralPath $path) {
            try { Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop }
            catch { $cleanupErrors.Add("清理卸载注册表项 [$path] 失败: $($_.Exception.Message)") }
        }
    }

    # 8. 注销防火墙规则 (统一复用 _firewall.ps1 PersistentStore 算子)
    try {
        [void](& $firewall -Task RemoveRules -Names @($fwRules.Name))
        Write-Host "✓ 已注销天翼云盘防火墙入站阻断规则。" -ForegroundColor Green
    } catch {
        $cleanupErrors.Add("移除防火墙规则失败: $($_.Exception.Message)")
    }

    # 9. 清理资源管理器虚拟盘入口
    try { Clean-SyncDiskNamespace } catch { $cleanupErrors.Add("清理资源管理器虚拟盘入口失败: $($_.Exception.Message)") }

    # 10. 清理程序本体空目录 (原厂卸载后仅自底向上清理纯空目录，未知非空残留不强删，移交 HumanHandoff)
    $manualCleanupCmds = [System.Collections.Generic.List[string]]::new()
    if (Test-Path -LiteralPath $InstallDir) {
        try {
            if (Remove-EmptyDirectoryTree -RootDir $InstallDir) {
                Write-Host "✓ 软件本体空目录已清除。" -ForegroundColor Green
            } else {
                Write-Host "   - [安全保留] 安装目录内存在原厂未移除的非空残留，已跳过递归删除: $InstallDir" -ForegroundColor Yellow
                $manualCleanupCmds.Add("Remove-Item -LiteralPath '$InstallDir' -Recurse -Force")
            }
        } catch {
            $cleanupErrors.Add("清理安装目录 [$InstallDir] 失败: $($_.Exception.Message)")
        }
    }

    # 11. 统一 L1/L3 数据分级：保留 %APPDATA%\ecloud (L1) 并输出手动清理命令，仅清理 %LOCALAPPDATA%\ecloud (L3 缓存)
    $ecloudRoaming = Join-Path $env:APPDATA "ecloud"
    if (Test-Path -LiteralPath $ecloudRoaming) {
        Write-Host "   - [数据安全保护] 账号配置与历史目录已保留: $ecloudRoaming" -ForegroundColor Green
        $manualCleanupCmds.Add("Remove-Item -LiteralPath '$ecloudRoaming' -Recurse -Force")
    }

    $ecloudLocal = Join-Path $env:LOCALAPPDATA "ecloud"
    if (Test-Path -LiteralPath $ecloudLocal) {
        $item = Get-Item -LiteralPath $ecloudLocal -Force -ErrorAction Stop
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            $cleanupErrors.Add("本地缓存目录为重解析点，拒绝递归删除: $ecloudLocal")
        } else {
            try {
                Remove-Item -LiteralPath $ecloudLocal -Recurse -Force -ErrorAction Stop
                Write-Host "   - 已清理本地易失缓存目录: $ecloudLocal" -ForegroundColor DarkGray
            } catch { $cleanupErrors.Add("清理目录 [$ecloudLocal] 失败: $($_.Exception.Message)") }
        }
    }

    if ($manualCleanupCmds.Count -gt 0) {
        Write-Information -Tags HumanHandoff -InformationAction Continue -MessageData ("天翼云盘本体已卸载，以下保留目录/非空残留未自动删除。请核查确认后按需手动清理：`n" + ($manualCleanupCmds -join "`n"))
    }

    if ($cleanupErrors.Count -gt 0) {
        throw "天翼云盘本体已卸载，但残留清理存在 $($cleanupErrors.Count) 项失败：$($cleanupErrors -join '; ')"
    }
    Write-Host "`n✓ [清洁卸载完成] 天翼云盘客户端本体已退役，声明残留已审计清理。`n" -ForegroundColor Green
    return
}

# ==============================================================================
# 4. 阶段 1 & 2: 全量只读嗅探与差异呈现 (Plan & Diff)
# ==============================================================================
Write-Host "`n====================================================================" -ForegroundColor Cyan
Write-Host "  应用生命周期管理与基线巡检: $AppName (pwsh 7+)" -ForegroundColor Cyan
Write-Host ("  操作意图: {0} | 授权方式: 交互审查 | 部署路径: {1}" -f $Action, $InstallDir) -ForegroundColor DarkGray
Write-Host "====================================================================" -ForegroundColor Cyan

if (-not [string]::IsNullOrWhiteSpace($InstallerPath) -and -not (Test-Path -LiteralPath $InstallerPath -PathType Leaf)) {
    throw "指定的离线安装包路径不存在: [$InstallerPath]。"
}

# 4.1 嗅探实机程序状态、核心运行时载荷完整性与版本 (含 uninst.exe 双核完整性)
$hasAppExe = Test-Path -LiteralPath $AppExe -PathType Leaf
$uninstExePath = Join-Path $InstallDir "uninst.exe"
$hasUninstExe = Test-Path -LiteralPath $uninstExePath -PathType Leaf
$appSoPath = Join-Path $InstallDir "data\app.so"
$resPakPath = Join-Path $InstallDir "resources.pak"
$v8SnapPath = Join-Path $InstallDir "v8_context_snapshot.bin"
$isPayloadIntact = ($hasAppExe -and $hasUninstExe -and (Test-Path -LiteralPath $appSoPath) -and (Test-Path -LiteralPath $resPakPath) -and (Test-Path -LiteralPath $v8SnapPath))
$isInstalled = $isPayloadIntact

$installedVersion = $null
if ($hasAppExe) {
    try {
        $rawVer = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($AppExe).FileVersion
        if ($rawVer) {
            $installedVersion = ($rawVer -split '\s+')[0].Trim()
        }
    } catch {
        $installedVersion = "未知版本"
    }
}

# 4.2 嗅探云端最新版本 (Sync 模式且未指定离线安装包时实行 Fail-Fast 硬阻断)
$latestInfo = $null
if (-not $InstallerPath -or -not (Test-Path -LiteralPath $InstallerPath)) {
    $latestInfo = Get-Cloud189LatestInfo -ThrowOnFailure:($Action -eq "Sync" -and (-not $isInstalled))
}
$targetVersion = if ($InstallerPath -and (Test-Path -LiteralPath $InstallerPath)) {
    try {
        $pkgVer = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($InstallerPath).FileVersion
        if ($pkgVer) { ($pkgVer -split '\s+')[0].Trim() } else { "离线包" }
    } catch { "离线包" }
} elseif ($latestInfo) {
    ($latestInfo.Version -split '\s+')[0].Trim()
} elseif ($installedVersion) {
    $installedVersion
} else {
    "<需联网探测>"
}

# 4.3 嗅探开始菜单快捷方式物理指向终态 (Unicode 安全解析)
$actualLnkTarget = Get-ShortcutTargetUnicode -LnkPath $startMenuLnk
$hasLnk = Test-Path $startMenuLnk
$isLnkAligned = ($hasLnk -and $actualLnkTarget -and (($actualLnkTarget -replace '/', '\') -eq $AppExe))

# 4.4 跨视图深度融合探测开机自启动项 (防单视图短路)
$activeRunEntries = [System.Collections.Generic.List[string]]::new()
foreach ($rPath in $runKeyCandidatePaths) {
    $prop = Get-ItemProperty -Path $rPath -Name $runKeyName -ErrorAction SilentlyContinue
    if ($null -ne $prop -and $null -ne $prop.$runKeyName) {
        $activeRunEntries.Add("$rPath -> $([string]$prop.$runKeyName)")
    }
}
$hasRunDrift = ($activeRunEntries.Count -gt 0)
$actualRunDesc = if ($hasRunDrift) { ($activeRunEntries -join "; ") } else { "已清除 (禁用自启)" }

# 4.5 嗅探核心原厂定位项 (HKLM WOW6432Node\ecloud -> InstallDir)
$hklmAppProp = Get-ItemProperty -Path $hklmAppKey -ErrorAction SilentlyContinue
$isHklmAppAligned = ($hasAppExe -and $null -ne $hklmAppProp -and $hklmAppProp.InstallDir -eq $InstallDir)
$actualHklmAppDesc = if ($isHklmAppAligned) {
    "已对齐 ($hklmAppKey)"
} elseif ($null -ne $hklmAppProp) {
    "偏离 ($($hklmAppProp.InstallDir))"
} elseif ($hasAppExe) {
    "缺失 (需写入定位键)"
} else {
    "未安装"
}

# 4.6 跨视图嗅探 Windows 卸载注册表登记 (核验官方原厂格式、精确路径绑定与物理存在性且杜绝自指向残留)
$uninstRegistrations = Get-ECloudUninstallRegistration
$hasSelfRefUninst = (@($uninstRegistrations | Where-Object { $_.IsSelfReferencing }).Count -gt 0)
$officialUninst = @($uninstRegistrations | Where-Object { -not $_.IsSelfReferencing -and $_.Path -like '*WOW6432Node*' }) | Select-Object -First 1
$expectedUninstNorm = [IO.Path]::GetFullPath($uninstExePath)
$officialUninstNorm = $null
if ($officialUninst -and -not [string]::IsNullOrWhiteSpace($officialUninst.UninstallString)) {
    $rawUninst = $officialUninst.UninstallString.Trim().Trim('"')
    if ([IO.Path]::IsPathFullyQualified($rawUninst)) {
        try { $officialUninstNorm = [IO.Path]::GetFullPath($rawUninst) } catch { $officialUninstNorm = $null }
    }
}
$isOfficialUninstBound = ($null -ne $officialUninstNorm -and $officialUninstNorm -ieq $expectedUninstNorm)
$isUninstallRegValid = ($hasAppExe -and $hasUninstExe -and $null -ne $officialUninst -and -not $hasSelfRefUninst -and $isOfficialUninstBound)
$actualUninstDesc = if ($hasSelfRefUninst) {
    "存在旧自指向卸载登记 (需清理)"
} elseif ($isOfficialUninstBound -and -not $hasUninstExe) {
    "卸载程序物理文件丢失 (uninst.exe 缺失)"
} elseif ($isOfficialUninstBound) {
    "已对齐官方卸载格式 (uninst.exe)"
} elseif ($officialUninst) {
    "卸载路径偏离 ($($officialUninst.UninstallString))"
} elseif ($hasAppExe) {
    "官方卸载登记缺失"
} else {
    "未安装 (无登记)"
}

# 4.7 嗅探资源管理器「此电脑」同步盘虚拟入口 (禁用同步盘基线)
$syncDiskEntries = Get-SyncDiskNamespaceEntries
$hasSyncDiskDrift = ($syncDiskEntries.Length -gt 0)
$actualSyncDiskDesc = if ($hasSyncDiskDrift) { "存在虚拟盘残留 (" + ($syncDiskEntries -join ", ") + ")" } else { "已清除 (纯净视图)" }

# 4.8 读取本地持久化规则及应用、协议、地址与端口过滤器
$fwTcpState = Get-AppFirewallState $fwRules[0]
$fwUdpState = Get-AppFirewallState $fwRules[1]

# 4.9 组装全域原子受控规格清单
$isClientAligned = ($isInstalled -and (Compare-VersionAligned -LocalVer $installedVersion -TargetVer $targetVersion))
$expectedClientVer = if ($isClientAligned) { $installedVersion } else { $targetVersion }
$actualClientDesc = if ($isInstalled) {
    "已部署 (v$installedVersion)"
} elseif ($hasAppExe) {
    "载荷残缺 (缺少核心运行时)"
} else {
    "未安装"
}
$Specs = @(
    [PSCustomObject]@{
        Module   = "本体"
        Property = "客户端本体 (eCloud.exe)"
        Expected = "已部署 (v$expectedClientVer)"
        Actual   = $actualClientDesc
        IsMatch  = $isClientAligned
        Purpose  = "通过 7z 纯净展开 64 位天翼云盘原生客户端，彻底规避官方安装器外壳弹窗与强制常驻"
        Impact   = "部署至 $InstallDir，占用物理磁盘空间约 520MB，零流氓后台常驻"
    },
    [PSCustomObject]@{
        Module   = "系统"
        Property = "原厂定位索引 (InstallDir)"
        Expected = "已对齐 ($hklmAppKey)"
        Actual   = $actualHklmAppDesc
        IsMatch  = if ($hasAppExe) { $isHklmAppAligned } else { $true }
        Purpose  = "100% 对齐原厂 HKLM 注册表安装定位键，保证客户端子模块能完整检索自身安装目录"
        Impact   = "与官方安装器写入的系统索引完全同构，消除解包环境下的路径寻址异常"
    },
    [PSCustomObject]@{
        Module   = "集成"
        Property = "开始菜单启动快捷方式"
        Expected = "已对齐 ($startMenuLnk -> $AppExe)"
        Actual   = if ($isLnkAligned) { "已对齐 ($startMenuLnk -> $AppExe)" } elseif ($hasLnk) { "指向偏离 ($actualLnkTarget)" } else { "未配置" }
        IsMatch  = $isLnkAligned
        Purpose  = "向 Windows 开始菜单注册直观的启动入口与高分辨率图标索引"
        Impact   = "便于通过开始菜单或任务栏检索框进行秒级拼音检索与快速唤起"
    },
    [PSCustomObject]@{
        Module   = "集成"
        Property = "Windows 已安装应用列表登记"
        Expected = "已对齐官方卸载格式 (uninst.exe)"
        Actual   = $actualUninstDesc
        IsMatch  = if ($hasAppExe) { $isUninstallRegValid } else { (-not $hasSelfRefUninst) }
        Purpose  = "对齐原厂 Uninstall 登记格式并将卸载命令指向 uninst.exe，彻底切断脚本自指向反模式"
        Impact   = "使系统设置与 BCU 能原生识别原厂卸载核心，杜绝递归循环调用与卸载挽留弹窗"
    },
    [PSCustomObject]@{
        Module   = "网络"
        Property = "防火墙 TCP 全网段入站阻断"
        Expected = "已阻断入站 (Block)"
        Actual   = if ($fwTcpState.IsMatch) { "已阻断入站 (Block)" } elseif ($fwTcpState.Exists) { "规则配置偏离" } else { "本地受控规则缺失" }
        IsMatch  = $fwTcpState.IsMatch
        Purpose  = "配置客户端本地 TCP 入站阻断规则，覆盖所有网络配置文件、地址与端口"
        Impact   = "仅管理本地应用规则；出站上传/下载不在此规则范围内，未进行实际流量验收"
    },
    [PSCustomObject]@{
        Module   = "网络"
        Property = "防火墙 UDP 全网段入站阻断"
        Expected = "已阻断入站 (Block)"
        Actual   = if ($fwUdpState.IsMatch) { "已阻断入站 (Block)" } elseif ($fwUdpState.Exists) { "规则配置偏离" } else { "本地受控规则缺失" }
        IsMatch  = $fwUdpState.IsMatch
        Purpose  = "配置客户端本地 UDP 入站阻断规则，覆盖所有网络配置文件、地址与端口"
        Impact   = "仅管理本地应用规则；规则缺失不直接等于端口暴露，仍受系统及上级策略影响"
    },
    [PSCustomObject]@{
        Module   = "配置"
        Property = "开机常驻自启动 (跨视图 Run 项)"
        Expected = "已清除 (禁用自启)"
        Actual   = $actualRunDesc
        IsMatch  = (-not $hasRunDrift)
        Purpose  = "跨原生 64 位与 32 位视图切断天翼云盘开机常驻自启动项"
        Impact   = "冷启动时不再自动拉起 500MB+ 的 CEF/Flutter 进程栈与后台轮询，释放内存与 CPU"
    },
    [PSCustomObject]@{
        Module   = "配置"
        Property = "资源管理器虚拟同步盘入口 (NameSpace)"
        Expected = "已清除 (纯净视图)"
        Actual   = $actualSyncDiskDesc
        IsMatch  = (-not $hasSyncDiskDrift)
        Purpose  = '清理并抑制资源管理器「此电脑」中未经授权的虚拟同步盘 CLSID 命名空间入口'
        Impact   = "保持资源管理器设备与驱动器列表整洁，避免死链图标与未配置挂载盘的视觉污染"
    }
)

# 渲染差异矩阵表格
& $console -Task RenderDiff -Specs $Specs

# ==============================================================================
# 5. 阶段 3: 审查门禁决策 (Gate)
# ==============================================================================
$diffs = @($Specs | Where-Object { -not $_.IsMatch })

function Assert-AppStopped {
    if (Get-Process -ErrorAction Stop | Where-Object ProcessName -in $ProcessNames) {
        throw '天翼云盘仍在运行，请结束传输并自行退出后重新执行。'
    }
}
if ($Action -eq 'Sync' -and $diffs.Count -gt 0) { Assert-AppStopped }

$proceed = & $console -Task ConfirmGate -Specs $diffs -Action $Action -AppName $AppName
if ($Action -eq "Check" -or -not $proceed) {
    return
}

# ==============================================================================
# 6. 阶段 4: 单向原子落盘 (Apply)
# ==============================================================================
Assert-AppStopped

# 6.1 清理历史自指向卸载项，杜绝 BCU 递归
Remove-SelfReferencingUninstall

# 6.2 程序本体 7z 纯净解包交付与版本化缓存 (先验签、7z t、暂存目录验核后再落盘)
$needBinaryDeploy = (-not $isInstalled) -or (-not (Compare-VersionAligned -LocalVer $installedVersion -TargetVer $targetVersion))
if ($needBinaryDeploy) {
    $installerPkg = $InstallerPath
    if ([string]::IsNullOrWhiteSpace($installerPkg)) {
        if (-not $latestInfo) {
            $latestInfo = Get-Cloud189LatestInfo -ThrowOnFailure
        }
        $targetVerClean = ($latestInfo.Version -split '\s+')[0].Trim()
        $cachedPkg = Join-Path $env:TEMP "ecloud-installer-$targetVerClean.exe"
        $isCacheHit = $false

        if (Test-Path -LiteralPath $cachedPkg) {
            $item = Get-Item -LiteralPath $cachedPkg -ErrorAction SilentlyContinue
            if ($item -and $item.Length -ge 100MB) {
                $sig = Get-AuthenticodeSignature -LiteralPath $cachedPkg -ErrorAction SilentlyContinue
                if ($sig -and $sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match '天翼数字生活科技有限公司') {
                    $isCacheHit = $true
                    Write-Host "   ✓ 命中已缓存的官方安装包: $cachedPkg ($([math]::Round($item.Length / 1MB, 1)) MB)" -ForegroundColor Green
                }
            }
            if (-not $isCacheHit) {
                Remove-Item -LiteralPath $cachedPkg -Force -ErrorAction Stop
            }
        }

        if (-not $isCacheHit) {
            Write-Host "`n↦ 正在准备获取天翼云盘官方安装包 (v$($latestInfo.Version))..." -ForegroundColor Cyan
            Invoke-DownloadFile -Url $latestInfo.DownloadUrl -OutFile $cachedPkg -Description "天翼云盘官方安装包 (v$($latestInfo.Version))" -MinBytes (100 * 1024 * 1024)
            $dlSig = Get-AuthenticodeSignature -LiteralPath $cachedPkg -ErrorAction Stop
            if ($dlSig.Status -ne 'Valid' -or $dlSig.SignerCertificate.Subject -notmatch '天翼数字生活科技有限公司') {
                Remove-Item -LiteralPath $cachedPkg -Force -ErrorAction SilentlyContinue
                throw "下载的天翼云盘安装包未通过官方数字签名校验: $($dlSig.Status) / $($dlSig.SignerCertificate.Subject)"
            }
        }
        $installerPkg = $cachedPkg
    } else {
        $sig = Get-AuthenticodeSignature -LiteralPath $installerPkg -ErrorAction Stop
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch '天翼数字生活科技有限公司') {
            throw "指定的离线安装包 [$installerPkg] 未通过官方有效数字签名核验。"
        }
    }

    # 解包前复查运行态
    Assert-AppStopped

    # 定位 7z 引擎
    $7zExe = (Get-Command "7z.exe" -ErrorAction SilentlyContinue).Source
    if (-not $7zExe) {
        $scoopRoot = if ($env:SCOOP -and (Test-Path -LiteralPath $env:SCOOP)) { $env:SCOOP } else { "D:\prog\scoop" }
        $7zCandidate = Join-Path $scoopRoot "shims\7z.exe"
        if (Test-Path -LiteralPath $7zCandidate -PathType Leaf) { $7zExe = $7zCandidate }
    }
    if (-not $7zExe -or -not (Test-Path -LiteralPath $7zExe -PathType Leaf)) {
        throw "未找到 7z 解压引擎，请先就绪 7zip。"
    }

    # 解包前完整性自检 (7z t)
    $global:LASTEXITCODE = $null
    & $7zExe t $installerPkg *>$null
    $testExit = if ($null -ne $global:LASTEXITCODE) { $global:LASTEXITCODE } else { $LASTEXITCODE }
    if ($testExit -ne 0) {
        throw "安装包 7z 完整性自检 (7z t) 失败 (退出代码 $testExit)，已阻断解包。"
    }

    $stageDir = Join-Path $env:TEMP ("ecloud-stage-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $stageDir -Force -ErrorAction Stop | Out-Null
    try {
        Write-Host "`n↦ 正在通过 7z 暂存解包并校验天翼云盘载荷..." -ForegroundColor Cyan
        $global:LASTEXITCODE = $null
        $7zExtractArgs = @('x', $installerPkg, "-o$stageDir", '-y', "-xr!`$PLUGINSDIR", "-xr!`$TEMP")
        & $7zExe @7zExtractArgs | Out-Null
        $exitCode = if ($null -ne $global:LASTEXITCODE) { $global:LASTEXITCODE } else { $LASTEXITCODE }
        if ($exitCode -ne 0) {
            throw "7z 解包天翼云盘安装包失败 (退出代码 $exitCode)，请排查安装包或重试。"
        }

        $stageAppExe = Join-Path $stageDir "eCloud.exe"
        $stageUninstExe = Join-Path $stageDir "uninst.exe"
        $stageAppSo = Join-Path $stageDir "data\app.so"
        $stageResPak = Join-Path $stageDir "resources.pak"
        $stageV8Snap = Join-Path $stageDir "v8_context_snapshot.bin"
        if (-not (Test-Path -LiteralPath $stageAppExe -PathType Leaf) -or
            -not (Test-Path -LiteralPath $stageUninstExe -PathType Leaf) -or
            -not (Test-Path -LiteralPath $stageAppSo -PathType Leaf) -or
            -not (Test-Path -LiteralPath $stageResPak -PathType Leaf) -or
            -not (Test-Path -LiteralPath $stageV8Snap -PathType Leaf)) {
            throw "暂存解包载荷不完整（缺少 eCloud.exe、uninst.exe 或核心运行时文件），未覆盖 $InstallDir。"
        }
        if (-not (Test-ValidPeFile $stageUninstExe)) {
            throw "解包后的 uninst.exe 不是有效的 Windows PE 可执行文件，未覆盖 $InstallDir。"
        }
        $exeSig = Get-AuthenticodeSignature -LiteralPath $stageAppExe -ErrorAction Stop
        if ($exeSig.Status -ne 'Valid' -or $exeSig.SignerCertificate.Subject -notmatch '天翼数字生活科技有限公司') {
            throw "解包后的 eCloud.exe 未通过官方数字签名校验，未覆盖 $InstallDir。"
        }
        $stagedVerRaw = ([System.Diagnostics.FileVersionInfo]::GetVersionInfo($stageAppExe).FileVersion -split '\s+')[0].Trim()
        if ([string]::IsNullOrWhiteSpace($stagedVerRaw)) {
            throw "解包后的 eCloud.exe 缺少有效 FileVersion 元数据，未覆盖 $InstallDir。"
        }
        if ($installedVersion -and $installedVersion -ne '未知版本' -and -not (Compare-VersionAligned -LocalVer $stagedVerRaw -TargetVer $installedVersion)) {
            throw "拒绝降级覆盖：解包载荷版本 ($stagedVerRaw) 低于已安装版本 ($installedVersion)。"
        }
        if ($latestInfo -and -not [string]::IsNullOrWhiteSpace($latestInfo.Version) -and -not (Compare-VersionAligned -LocalVer $stagedVerRaw -TargetVer $latestInfo.Version)) {
            throw "解包载荷版本 ($stagedVerRaw) 低于云端目标版本 ($($latestInfo.Version))，拒绝覆盖 $InstallDir。"
        }

        Assert-AppStopped
        Ensure-Dir $InstallDir
        Copy-Item -Path (Join-Path $stageDir '*') -Destination $InstallDir -Recurse -Force -ErrorAction Stop
    } finally {
        if (Test-Path -LiteralPath $stageDir) {
            try { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction Stop }
            catch { Write-Warning "清理天翼云盘暂存解包目录失败 [$stageDir]: $($_.Exception.Message)" }
        }
    }

    $cleanUninstExe = Join-Path $InstallDir "uninst.exe"
    $cleanAppSo = Join-Path $InstallDir "data\app.so"
    $cleanResPak = Join-Path $InstallDir "resources.pak"
    $cleanV8Snap = Join-Path $InstallDir "v8_context_snapshot.bin"
    if (-not (Test-Path -LiteralPath $AppExe -PathType Leaf) -or
        -not (Test-Path -LiteralPath $cleanUninstExe -PathType Leaf) -or
        -not (Test-Path -LiteralPath $cleanAppSo -PathType Leaf) -or
        -not (Test-Path -LiteralPath $cleanResPak -PathType Leaf) -or
        -not (Test-Path -LiteralPath $cleanV8Snap -PathType Leaf)) {
        throw "解包完成但未能定位核心执行文件 ($AppExe)、卸载核心 ($cleanUninstExe) 或核心运行时载荷 (data\app.so, resources.pak)；请检查安装包完整性。"
    }

    Write-Host "✓ 天翼云盘二进制本体解包并验签落盘完成。" -ForegroundColor Green
}

# 6.3 原厂注册表定位索引与 Windows 卸载登记 (100% 对齐官方结构，版本取自实机已安装 eCloud.exe)
if (-not $isHklmAppAligned -or -not $isUninstallRegValid -or $needBinaryDeploy) {
    Write-Host "↦ 正在单向对齐原厂注册表定位项 ($hklmAppKey)..." -ForegroundColor Cyan
    Ensure-RegKey $hklmAppKey
    Set-ItemProperty -LiteralPath $hklmAppKey -Name "InstallDir" -Value $InstallDir -Force -ErrorAction Stop

    Write-Host "↦ 正在规范登记 Windows 应用列表元数据 (原生对接 uninst.exe)..." -ForegroundColor Cyan
    Ensure-RegKey $officialUninstallKey

    $actualInstalledVer = ([System.Diagnostics.FileVersionInfo]::GetVersionInfo($AppExe).FileVersion -split '\s+')[0].Trim()
    if ([string]::IsNullOrWhiteSpace($actualInstalledVer)) {
        throw "无法从已安装的 $AppExe 读取有效文件版本号，拒绝写入空白卸载登记。"
    }
    $cleanUninstExe = Join-Path $InstallDir "uninst.exe"

    Set-ItemProperty -LiteralPath $officialUninstallKey -Name "DisplayName" -Value "天翼云盘 $actualInstalledVer" -Force -ErrorAction Stop
    Set-ItemProperty -LiteralPath $officialUninstallKey -Name "DisplayVersion" -Value $actualInstalledVer -Force -ErrorAction Stop
    Set-ItemProperty -LiteralPath $officialUninstallKey -Name "Publisher" -Value "天翼数字生活科技有限公司" -Force -ErrorAction Stop
    Set-ItemProperty -LiteralPath $officialUninstallKey -Name "InstallLocation" -Value $InstallDir -Force -ErrorAction Stop
    Set-ItemProperty -LiteralPath $officialUninstallKey -Name "DisplayIcon" -Value "$AppExe,0" -Force -ErrorAction Stop
    Set-ItemProperty -LiteralPath $officialUninstallKey -Name "UninstallString" -Value $cleanUninstExe -Force -ErrorAction Stop

    Write-Host "✓ 原厂注册表定位项与应用列表登记完成 (杜绝自指向反模式)。" -ForegroundColor Green
}

# 6.4 校准开始菜单快捷方式并跨视图压制开机自启动项
if (-not $isLnkAligned -or $needBinaryDeploy) {
    Write-Host "↦ 正在校准开始菜单快捷方式..." -ForegroundColor Cyan
    Save-ShortcutUnicode -LnkPath $startMenuLnk -TargetPath $AppExe -WorkingDir $InstallDir -Description "天翼云盘客户端" -IconLocation "$AppExe,0"
    Write-Host "✓ 开始菜单快捷方式校准完成 ($startMenuLnk)。" -ForegroundColor Green
}
$publicDesktopLnk = 'C:\Users\Public\Desktop\天翼云盘.lnk'
if (Test-Path $publicDesktopLnk) {
    Remove-Item -Path $publicDesktopLnk -Force -ErrorAction SilentlyContinue
}
$commonProgramsDir = "$([Environment]::GetFolderPath('CommonPrograms'))\天翼云盘"
if (Test-Path $commonProgramsDir) {
    Remove-Item -Path $commonProgramsDir -Recurse -Force -ErrorAction SilentlyContinue
}
if ($hasRunDrift -or $needBinaryDeploy) {
    Write-Host "↦ 正在清除跨视图开机常驻自启动注册表项..." -ForegroundColor Cyan
    foreach ($rPath in $runKeyCandidatePaths) {
        if (Get-ItemProperty -Path $rPath -Name $runKeyName -ErrorAction SilentlyContinue) {
            Remove-ItemProperty -Path $rPath -Name $runKeyName -Force -ErrorAction SilentlyContinue
        }
    }
    Write-Host "✓ 已成功禁用天翼云盘所有开机自启动项。" -ForegroundColor Green
}

# 6.5 治理资源管理器虚拟同步盘入口 (禁用同步盘)
if ($hasSyncDiskDrift -or $needBinaryDeploy) {
    Write-Host "↦ 正在清理资源管理器「此电脑」中的虚拟同步盘残留入口..." -ForegroundColor Cyan
    Clean-SyncDiskNamespace
    Write-Host "✓ 资源管理器同步盘虚拟入口治理完成。" -ForegroundColor Green
}

# 6.6 按同一规格收敛本地入站阻断规则并回读
[void](Sync-AppFirewallRules -Specs $fwRules)
Write-Host '✓ 本地 TCP/UDP 入站阻断规则及受控过滤器已回读核验；未验证实际流量或上级策略。' -ForegroundColor Green

# ==============================================================================
# 7. 阶段 5: 尾部简报与闭环交付 (Report)
# ==============================================================================
Write-Host "`n====================================================================" -ForegroundColor Green
Write-Host "  ✓ [$AppName] 工程基线与策略配置完成！" -ForegroundColor Green
Write-Host "====================================================================" -ForegroundColor Green

# 动态真待办：若已部署但从未登录过（AppData 不存在凭据），输出高价值登录指引
$hasCredentials = Test-Path (Join-Path $env:APPDATA "ecloud")
if ((Test-Path $AppExe) -and -not $hasCredentials -and $Action -eq "Sync") {
    Write-Information -Tags HumanHandoff -InformationAction Continue -MessageData '启动天翼云盘，使用手机客户端扫码或输入账号登录；脚本未检测到配置目录，请在应用内确认登录及同步状态。'
}
