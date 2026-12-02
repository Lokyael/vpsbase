#requires -Version 7.0
<#
.SYNOPSIS
    工作站核心原生应用生命周期轻聚合编排门面 (Thin Orchestrator Facade)。
.DESCRIPTION
    单锚点定位 $PSScriptRoot 并通过 AST 静态发现独立应用子脚本（语法错误或参数契约不符硬失败阻断）；
    仅负责交互/参数选择、动作透传与 HumanHandoff 去重收集，所有变更均需交互确认。
.PARAMETER Action
    操作模式：Sync（默认）、Check（只读）、Uninstall。
.PARAMETER Apps
    精确匹配应用标识列表（逗号分隔或 all，严格区分大小写）。
#>

[CmdletBinding()]
param(
    [ValidateSet("Sync", "Check", "Uninstall", "")]
    [string]$Action = "",

    [string[]]$Apps
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

# ==============================================================================
# 环境校验：PowerShell 7+ 与当前交互用户管理员提权校验
# ==============================================================================

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(544)
if (-not $isAdmin -and $Action -ne "Check") {
    throw "【权限错误】应用生命周期编排涉及系统特权、服务与系统级关联，必须以管理员身份运行！请右键 pwsh 选择 [以管理员身份运行] 后重新执行。"
}

if ($Action -ne "Check") {
    $desktopUser = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).UserName
    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    if ([string]::IsNullOrWhiteSpace($desktopUser) -or $desktopUser -ine $currentUser) {
        throw "【跨账号提权阻断】当前终端运行身份 [$currentUser] 与桌面登录用户 [$desktopUser] 不一致或桌面会话身份无法确认；请直接在桌面登录用户会话中以管理员身份运行。"
    }
}

$localCandidates = @(
    @(
        $(if ($PSScriptRoot) { $PSScriptRoot })
    ) | Where-Object { $_ -and (Test-Path $_) }
)

if ($localCandidates.Count -gt 0) {
    $AppsDir = (Get-Item $localCandidates[0]).FullName
} else {
    throw "应用脚本归档目录不存在: 未找到本地 apps 归档目录。"
}

# ==============================================================================
# 阶段 1: 基于契约的静态发现与元数据提取 (Plan - Zero-Cost AST Introspection)
# ==============================================================================
$DiscoveredApps = [ordered]@{}
$scriptFiles = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
foreach ($dir in (Get-ChildItem -Path $AppsDir -Directory | Where-Object { $_.Name -notin @('_shared', 'dev') } | Sort-Object Name)) {
    $entry = Join-Path $dir.FullName "$($dir.Name).ps1"
    if (-not (Test-Path -LiteralPath $entry -PathType Leaf)) {
        throw "应用目录 [$($dir.Name)] 缺少受控入口脚本: [$($dir.Name).ps1] ($($dir.FullName))。"
    }
    $scriptFiles.Add((Get-Item -LiteralPath $entry))
}

foreach ($file in $scriptFiles) {
    $appId = $file.BaseName.ToLower()

    # 使用 PowerShell 7+ 原生 AST 解析器，零执行、零副作用提取元数据与参数契约
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)

    if ($errors -and $errors.Count -gt 0) {
        throw "子脚本 [$($file.Name)] 存在语法解析错误，已阻断加载: $($errors[0].Message)"
    }

    # 从注释 Token 中高精度提取 .SYNOPSIS 首行作为展示名称
    $displayName = $appId
    $commentTokens = @($tokens | Where-Object { $_.Kind -eq "Comment" })
    foreach ($c in $commentTokens) {
        if ($c.Text -match '(?ms)\.SYNOPSIS\s*\r?\n\s*(.*?)(?=\r?\n\s*\.[A-Z]+|\r?\n\s*#>)') {
            $firstLine = ($matches[1].Trim() -split '\r?\n')[0].Trim()
            if (-not [string]::IsNullOrWhiteSpace($firstLine)) {
                $displayName = $firstLine
                break
            }
        }
    }

    # 校验生命周期核心参数契约支持度 (必须声明 -Action 且不得包含 -Yes)
    $paramNames = @()
    if ($ast.ParamBlock -and $ast.ParamBlock.Parameters) {
        $paramNames = @($ast.ParamBlock.Parameters.Name.VariablePath.UserPath)
    }

    $hasStandardContract = ($paramNames -ccontains "Action") -and ($paramNames -notcontains "Yes")
    if (-not $hasStandardContract) {
        throw "子脚本 [$($file.Name)] 未实现生命周期参数契约 (须声明 -Action 且不得包含 -Yes)。"
    }

    $DiscoveredApps[$appId] = [PSCustomObject]@{
        Id       = $appId
        Name     = $displayName
        FullName = $file.FullName
        FileLeaf = $file.Name
    }
}

# 基础运行时底座置顶优化 (确保应用全量流水线中优先对齐依赖底座)
if ($DiscoveredApps.Contains("runtimes")) {
    $rtObj = $DiscoveredApps["runtimes"]
    $DiscoveredApps.Remove("runtimes")
    $reordered = [ordered]@{ "runtimes" = $rtObj }
    foreach ($k in $DiscoveredApps.Keys) {
        $reordered[$k] = $DiscoveredApps[$k]
    }
    $DiscoveredApps = $reordered
}

$allAppIds = @($DiscoveredApps.Keys)
if ($allAppIds.Count -eq 0) {
    throw "未在 [$AppsDir] 下发现任何符合规范契约的应用子脚本。"
}

# ==============================================================================
# 辅助函数：严格精确应用标识校验 (Exact Match Only, Case-Sensitive)
# ==============================================================================
function Resolve-AppId {
    param(
        [string]$InputKey,
        [string[]]$AvailableIds
    )

    $key = $InputKey.Trim()
    if ([string]::IsNullOrWhiteSpace($key)) { return $null }

    if ($AvailableIds -ccontains $key) {
        return $key
    }

    throw "未找到匹配标识 [-Apps $InputKey] 的受控应用（严格区分大小写）。当前可用应用: [$($AvailableIds -join ', ')]。"
}

# ==============================================================================
# 阶段 2: 交互式审查门禁与模式选择 (Gate)
# ==============================================================================
Write-Host "`n====================================================================" -ForegroundColor Yellow
Write-Host "   工作站核心原生应用轻聚合编排门面 (Thin Orchestrator pwsh 7+)  " -ForegroundColor Yellow
Write-Host "====================================================================" -ForegroundColor Yellow

$StatusBoard = [System.Collections.Generic.List[PSCustomObject]]::new()
$index = 1
foreach ($k in $allAppIds) {
    $item = $DiscoveredApps[$k]
    $StatusBoard.Add([PSCustomObject]@{
        序号     = $index
        应用标识 = $item.Id
        描述名称 = $item.Name
        物理脚本 = $item.FileLeaf
    })
    $index++
}
$StatusBoard | Format-Table -AutoSize

$selectedIds = [System.Collections.Generic.List[string]]::new()

# 1. 判定目标应用范围
if ($PSBoundParameters.ContainsKey('Apps')) {
    $rawKeys = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($Apps)) {
        if ([string]::IsNullOrWhiteSpace($entry)) {
            throw "参数 -Apps 包含空标识；请提供有效应用标识或 'all'。"
        }
        foreach ($sub in $entry.Split(',')) {
            $trimmed = $sub.Trim()
            if ([string]::IsNullOrWhiteSpace($trimmed)) {
                throw "参数 -Apps 包含空分隔项: [$entry]；请修正应用列表。"
            }
            $rawKeys.Add($trimmed)
        }
    }

    if ($rawKeys.Count -eq 0) {
        throw "参数 -Apps 不能为空；请提供有效应用标识或 'all'。"
    }

    if ($rawKeys -ccontains "all" -or $rawKeys -ccontains "*") {
        if ($rawKeys.Count -gt 1) {
            throw "参数 -Apps 中的 'all'/'*' 不得与其他应用标识混用: [$($rawKeys -join ', ')]。"
        }
        foreach ($k in $allAppIds) { $selectedIds.Add([string]$k) }
    } else {
        foreach ($s in $rawKeys) {
            $resolved = Resolve-AppId -InputKey $s -AvailableIds $allAppIds
            if ($resolved -and -not $selectedIds.Contains($resolved)) {
                $selectedIds.Add($resolved)
            }
        }
    }
}

if ($selectedIds.Count -eq 0) {
    Write-Host "↵ 请选择要纳入本次编排的应用:" -ForegroundColor Cyan
    Write-Host "   - 输入序号多选 (例如: 1,3)" -ForegroundColor Gray
    Write-Host "   - 输入 'A' 或 'all' 选中全量应用" -ForegroundColor Gray
    Write-Host "   - 输入 'Q' 退出`n" -ForegroundColor Gray

    $inputChoice = Read-Host "选择要处理的软件 [默认: A 全选]"
    if ([string]::IsNullOrWhiteSpace($inputChoice) -or $inputChoice.Trim().ToUpper() -eq "A" -or $inputChoice.Trim().ToLower() -eq "all") {
        foreach ($k in $allAppIds) { $selectedIds.Add([string]$k) }
    } elseif ($inputChoice.Trim().ToUpper() -eq "Q") {
        Write-Host "操作已由用户取消，安全退出。`n" -ForegroundColor Yellow
        return
    } else {
        $indices = @($inputChoice.Split(',') | ForEach-Object { $_.Trim() })
        foreach ($idxStr in $indices) {
            if ([string]::IsNullOrWhiteSpace($idxStr) -or $idxStr -notmatch '^\d+$') {
                throw "无效的应用选择输入 [$idxStr]；请输入有效序号、A/all 或 Q。"
            }
            $idx = [int]$idxStr
            if ($idx -lt 1 -or $idx -gt $allAppIds.Count) {
                throw "应用序号 [$idx] 超出范围 (1..$($allAppIds.Count))。"
            }
            $picked = $allAppIds[$idx - 1]
            if (-not $selectedIds.Contains($picked)) {
                $selectedIds.Add($picked)
            }
        }
    }
}

if ($selectedIds.Count -eq 0) {
    throw "未选定任何有效应用，编排器阻断退出。"
}

# 2. 判定生命周期操作模式
if ([string]::IsNullOrWhiteSpace($Action)) {
    Write-Host "`n↵ 请选择生命周期模式:" -ForegroundColor Cyan
    Write-Host "  [1] 增量对齐受控基线 (Sync)     - 推荐：缺失/版本漂移则装、偏离则修，保留用户数据" -ForegroundColor White
    Write-Host "  [2] 状态体检只读巡检 (Check)    - 只读比对受控属性 Diff，零写入安全退出" -ForegroundColor Green
    Write-Host "  [3] 清洁卸载退役 (Uninstall)    - 调用固定提供者退役本体并清理声明残留 (保留保护数据并输出手动清残命令)" -ForegroundColor Yellow
    Write-Host "  [Q] 退出编排器`n" -ForegroundColor Gray

    $modeChoice = Read-Host "选择操作模式 [默认: 1 (Sync 增量对齐)]"
    $trimmedMode = $modeChoice.Trim()
    if ($trimmedMode.ToUpper() -eq "Q") {
        Write-Host "操作已由用户取消，安全退出。`n" -ForegroundColor Yellow
        return
    }
    $Action = switch -Exact ($trimmedMode) {
        ""  { "Sync" }
        "1" { "Sync" }
        "2" { "Check" }
        "3" { "Uninstall" }
        default { throw "无效的操作模式输入 [$modeChoice]；请输入 1、2、3、Q 或直接回车。" }
    }
}

# BCU 自身由 Scoop 退役；仅调整调度顺序，不在门面探测应用状态。
# 仅前序卸载抛出异常时自动保留 BCU；用户在前序应用主动拒绝确认不视为失败，由 BCU 自身交互确认决定去留。
if ($Action -eq 'Uninstall' -and $selectedIds.Contains('bulk-crap-uninstaller')) {
    [void]$selectedIds.Remove('bulk-crap-uninstaller')
    $selectedIds.Add('bulk-crap-uninstaller')
}

Write-Host "`n∘ 编排目标: [ $($selectedIds -join ', ') ] | 执行模式: [ $Action ]`n" -ForegroundColor Green

# ==============================================================================
# 阶段 3: 单向流水线调度 (Apply)
# ==============================================================================
$humanHints = [Collections.Generic.List[object]]::new()
$hasModuleFailure = $false

foreach ($key in $selectedIds) {
    if ($Action -eq 'Uninstall' -and $key -ceq 'bulk-crap-uninstaller' -and $hasModuleFailure) {
        Write-Warning '前序应用卸载抛出异常，保留 BCU 管理工具；请处理后单独退役。'
        continue
    }
    $app = $DiscoveredApps[$key]
    Write-Host "`n════════════════════════════════════════════════════════════════════" -ForegroundColor DarkCyan
    Write-Host "↦ 正在调度应用子系统: $($app.Name) [$($app.Id)]" -ForegroundColor Cyan
    Write-Host "════════════════════════════════════════════════════════════════════" -ForegroundColor DarkCyan

    try {
        $splat = @{ Action = $Action }
        & $app.FullName @splat 6>&1 | ForEach-Object {
            if ($_ -is [Management.Automation.InformationRecord]) {
                if ($_.Tags -contains 'HumanHandoff') {
                    $humanHints.Add([pscustomobject]@{ Source = $app.Name; Message = [string]$_.MessageData })
                } elseif ($_.Tags -contains 'PSHOST') {
                    $hostMessage = @{ Object = $_.MessageData.Message; NoNewline = $_.MessageData.NoNewLine }
                    if ($null -ne $_.MessageData.ForegroundColor) { $hostMessage.ForegroundColor = $_.MessageData.ForegroundColor }
                    if ($null -ne $_.MessageData.BackgroundColor) { $hostMessage.BackgroundColor = $_.MessageData.BackgroundColor }
                    Write-Host @hostMessage
                } else {
                    Write-Information -MessageData $_.MessageData -Tags $_.Tags -InformationAction Continue
                }
            } else {
                Write-Output $_
            }
        }
    } catch {
        $hasModuleFailure = $true
        Write-Error "应用 [$($app.Name)] 执行异常: $_" -ErrorAction Continue
    }
}

# ==============================================================================
# 阶段 4: 仅汇集子脚本明确交付的人类待办
# ==============================================================================
if ($humanHints.Count -gt 0) {
    Write-Host "`n↳ [人类待办] 以下提示由对应子脚本交付，不表示执行成功或基线合规：" -ForegroundColor Cyan
    $seenHints = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($hint in $humanHints) {
        if ($seenHints.Add("$($hint.Source)`n$($hint.Message)")) {
            Write-Host "`n[$($hint.Source)] $($hint.Message)" -ForegroundColor Yellow
        }
    }
}
if ($hasModuleFailure) { throw '应用生命周期调度包含失败模块；请处理实时错误和人类待办后重试。' }
