#requires -Version 7.0
<#
.SYNOPSIS
    应用生命周期控制台呈现与守门算子 (Console & Gatekeeper)
.DESCRIPTION
    无状态终端看板与交互确认算子：视觉输出直出控制台，管道仅回传布尔决策值；不调用 exit。
    支持 RenderDiff（受控属性看板，按 CJK 宽度与真实视口截断）、ConfirmGate（变更授权）与 ConfirmUninstall（卸载确认）。
.PARAMETER Task
    执行任务：RenderDiff、ConfirmGate、ConfirmUninstall。
.PARAMETER Specs
    受控属性规格对象数组。
.PARAMETER Action
    生命周期动作：Sync、Check、Uninstall。
.PARAMETER AppName
    应用展示名称。
.PARAMETER UserDataList
    ConfirmUninstall 展示的受控数据与保留边界列表。
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("RenderDiff", "ConfirmGate", "ConfirmUninstall")]
    [string]$Task,

    [System.Collections.IList]$Specs,

    [string]$Action = "Sync",

    [string]$AppName = "应用",

    [string[]]$UserDataList = @()
)

$ErrorActionPreference = "Stop"

function Get-CharDisplayWidth([char]$Ch) {
    $code = [int]$Ch
    if (($code -ge 0x1100 -and $code -le 0x115F) -or
        ($code -ge 0x2E80 -and $code -le 0x9FFF) -or
        ($code -ge 0xAC00 -and $code -le 0xD7A3) -or
        ($code -ge 0xF900 -and $code -le 0xFAFF) -or
        ($code -ge 0xFE10 -and $code -le 0xFE6F) -or
        ($code -ge 0xFF00 -and $code -le 0xFF60) -or
        ($code -ge 0xFFE0 -and $code -le 0xFFE6)) {
        return 2
    }
    return 1
}

function Truncate-Cell([string]$Text, [int]$MaxLength = 24) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return "-" }
    $totalWidth = 0
    foreach ($ch in $Text.ToCharArray()) {
        $totalWidth += Get-CharDisplayWidth $ch
    }
    if ($totalWidth -le $MaxLength) { return $Text }
    $budget = [Math]::Max(1, $MaxLength - 3)
    $sb = [System.Text.StringBuilder]::new()
    $acc = 0
    foreach ($ch in $Text.ToCharArray()) {
        $w = Get-CharDisplayWidth $ch
        if (($acc + $w) -gt $budget) { break }
        [void]$sb.Append($ch)
        $acc += $w
    }
    return ($sb.ToString() + "...")
}

# ==============================================================================
# Task: RenderDiff (受控属性看板呈现)
# ==============================================================================
if ($Task -eq "RenderDiff") {
    if (-not $Specs -or $Specs.Count -eq 0) {
        Write-Host "∅ 未传入受控规格清单，跳过看板渲染。" -ForegroundColor DarkGray
        return
    }

    $targetWidth = try {
        $w = [System.Console]::WindowWidth
        if ($w -gt 0) { $w } else { 120 }
    } catch { 120 }

    $propWidth = if ($targetWidth -lt 100) { [Math]::Max(14, [int][Math]::Floor(($targetWidth - 20) * 0.36)) } else { 28 }
    $valWidth = if ($targetWidth -lt 100) { [Math]::Max(12, [int][Math]::Floor(($targetWidth - 20) * 0.30)) } else { 22 }

    $alignedCount = 0
    $rows = foreach ($s in $Specs) {
        $isMatch = if ($null -ne $s.IsMatch) { [bool]$s.IsMatch } else { [string]$s.Expected -eq [string]$s.Actual }
        if ($isMatch) { $alignedCount++ }

        $statusSymbol = if ($isMatch) { " ✓" } else { " ◊" }

        $actualRaw = if ($null -ne $s.Actual) { [string]$s.Actual } else { "-" }

        [PSCustomObject]@{
            状态 = $statusSymbol
            模块 = if ($s.Module) { [string]$s.Module } else { "受控" }
            属性 = Truncate-Cell ([string]$s.Property) $propWidth
            实机 = Truncate-Cell $actualRaw $valWidth
            基线 = Truncate-Cell ([string]$s.Expected) $valWidth
        }
    }

    Write-Host "`n↦ [巡检看板] 原子受控属性审计清单:" -ForegroundColor Cyan
    $rows | Format-Table -AutoSize | Out-String -Width $targetWidth | Write-Host
    Write-Host ("巡检统计: 共 {0} 项受控属性 | 已就绪 {1} 项 | 存在偏离 {2} 项`n" -f $rows.Count, $alignedCount, ($rows.Count - $alignedCount)) -ForegroundColor Cyan
    return
}

# ==============================================================================
# Task: ConfirmGate (变更授权门禁与放行决策)
# ==============================================================================
if ($Task -eq "ConfirmGate") {
    $diffs = @()
    if ($Specs -and $Specs.Count -gt 0) {
        $diffs = @($Specs | Where-Object {
            if ($null -ne $_.IsMatch) { -not $_.IsMatch } else { [string]$_.Expected -ne [string]$_.Actual }
        })
    }

    if ($diffs.Count -eq 0) {
        Write-Host "✓ 全部原子受控属性均已符合工程基线，无需任何配置变更。`n" -ForegroundColor Green
        return $false
    }

    Write-Host "◊ 检测到以下 $($diffs.Count) 处受控属性偏离工程基线，待执行对齐变更:" -ForegroundColor Yellow
    foreach ($d in $diffs) {
        $propName = if ($d.Property) { $d.Property } else { "未指定属性" }
        Write-Host ("`n↦ 属性: {0}" -f $propName) -ForegroundColor Cyan
        if ($d.Purpose) { Write-Host ("   [目的] {0}" -f $d.Purpose) -ForegroundColor Gray }
        if ($d.Impact) { Write-Host ("   [影响] {0}" -f $d.Impact) -ForegroundColor DarkYellow }
    }
    Write-Host ""

    if ($Action -eq "Check") {
        Write-Host "∅ 当前为只查不改模式 (-Action Check)，已输出受控属性偏离审计，安全退出。`n" -ForegroundColor DarkGray
        return $false
    }

    $gateInput = (Read-Host "按回车 [Enter] 确认执行上述请求，或输入 [Q] 退出").Trim()
    if ($gateInput -notin @('', 'Y', 'y', 'YES', 'yes', 'Q', 'q', 'QUIT', 'quit', 'N', 'n', 'NO', 'no')) {
        throw '无效授权输入；未执行本模块写入。'
    }
    if ($gateInput -match '^(q|quit|n|no)$') {
        Write-Host "∅ 用户已主动取消执行，安全退出。`n" -ForegroundColor DarkGray
        return $false
    }

    Write-Host "✓ 变更授权已通过，正在应用基线...`n" -ForegroundColor Cyan
    return $true
}

# ==============================================================================
# Task: ConfirmUninstall (退役确认与数据保护防呆)
# ==============================================================================
if ($Task -eq "ConfirmUninstall") {
    $hasDeclaredData = $UserDataList -and $UserDataList.Count -gt 0
    if ($hasDeclaredData) {
        Write-Host "`n◊ [清洁卸载警示] 即将退役 $AppName 本体并彻底清理受控配置与声明残留！" -ForegroundColor Yellow
    } else {
        Write-Host "`n◊ 即将退役 $AppName 本体；未声明用户数据清理。" -ForegroundColor Yellow
    }
    if ($hasDeclaredData) {
        Write-Host "∘ 【即将被清理的受控配置与声明数据】:" -ForegroundColor Cyan
        foreach ($d in $UserDataList) {
            Write-Host ("   - {0}" -f $d) -ForegroundColor Gray
        }
        Write-Host "∘ 注：个人文档、外部项目等非声明数据受硬边界保护，绝不触碰。`n" -ForegroundColor DarkCyan
    }

    $promptText = if ($hasDeclaredData) { "确认退役 $AppName 并清理其声明数据? [y/N]" } else { "确认退役 $AppName 本体（保留用户数据）? [y/N]" }
    $confirm = (Read-Host $promptText).Trim()
    if ($confirm -match '^(y|yes)$') {
        return $true
    } else {
        Write-Host "∅ 用户已取消卸载操作，安全退出。`n" -ForegroundColor DarkGray
        return $false
    }
}
