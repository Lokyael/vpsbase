#requires -Version 7.0
<#
.SYNOPSIS
    应用生命周期域私有入站阻断防火墙规则算子 (Firewall Helper)
.DESCRIPTION
    无状态 PersistentStore 入站阻断规则算子，仅接收纯数据规格（GetState 只读探针 / SyncRules 幂等收敛与回读 / RemoveRules 清理）；
    全量校验方向、配置域、程序、协议、地址、端口、Service=Any 与 InterfaceType=Any，多规则中途失败报告已落盘清单。
.PARAMETER Task
    执行任务：GetState、SyncRules、RemoveRules。
.PARAMETER Spec
    单条规则规格哈希表（Name、Program、Protocol、可选 Desc），用于 GetState。
.PARAMETER Specs
    规则规格哈希表数组，用于 SyncRules。
.PARAMETER Names
    待清理的规则名称或受控通配模式数组，用于 RemoveRules。
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("GetState", "SyncRules", "RemoveRules")]
    [string]$Task,

    [hashtable]$Spec,

    [object[]]$Specs,

    [string[]]$Names
)

$ErrorActionPreference = "Stop"

function Get-AppFirewallState {
    param([hashtable]$Spec)

    $expected = "Enabled=True; Direction=Inbound; Action=Block; Profile=Any; Program=$($Spec.Program); Protocol=$($Spec.Protocol); Service=Any; InterfaceType=Any; LocalAddress=Any; RemoteAddress=Any; LocalPort=Any; RemotePort=Any"
    try {
        $rules = @(Get-NetFirewallRule -PolicyStore PersistentStore -Name $Spec.Name -ErrorAction Stop)
    } catch {
        if ($_.CategoryInfo.Category -ne [Management.Automation.ErrorCategory]::ObjectNotFound) { throw }
        $rules = @()
    }
    if ($rules.Count -eq 0) {
        return [pscustomobject]@{ Name = $Spec.Name; Exists = $false; IsMatch = $false; Expected = $expected; Actual = '本地受控规则缺失' }
    }
    if ($rules.Count -ne 1) { throw "本地规则名称不唯一: $($Spec.Name)" }
    $rule = $rules[0]
    $application = @(Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop)
    $port = @(Get-NetFirewallPortFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop)
    $address = @(Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop)
    $serviceFilter = @(Get-NetFirewallServiceFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop)
    $ifaceFilter = @(Get-NetFirewallInterfaceTypeFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop)
    if ($application.Count -ne 1 -or $port.Count -ne 1 -or $address.Count -ne 1 -or $serviceFilter.Count -ne 1 -or $ifaceFilter.Count -ne 1) {
        throw "无法完整读取本地规则过滤器: $($Spec.Name)"
    }
    $actual = [ordered]@{
        Enabled = [string]$rule.Enabled
        Direction = [string]$rule.Direction
        Action = [string]$rule.Action
        Profile = [string]$rule.Profile
        Program = [string]$application[0].Program
        Protocol = [string]$port[0].Protocol
        Service = [string]$serviceFilter[0].Service
        InterfaceType = [string]$ifaceFilter[0].InterfaceType
        LocalAddress = @($address[0].LocalAddress) -join ','
        RemoteAddress = @($address[0].RemoteAddress) -join ','
        LocalPort = @($port[0].LocalPort) -join ','
        RemotePort = @($port[0].RemotePort) -join ','
    }
    $protocolNumber = if ($Spec.Protocol -eq 'TCP') { '6' } else { '17' }
    $profiles = @(([string]$rule.Profile -split ',') | ForEach-Object { $_.Trim() } | Sort-Object -Unique)
    $allProfiles = $actual.Profile -in @('Any', '0', '7') -or ($profiles -join ',') -eq 'Domain,Private,Public'
    $isMatch = $actual.Enabled -eq 'True' -and $actual.Direction -eq 'Inbound' -and
        $actual.Action -eq 'Block' -and $allProfiles -and
        [string]::Equals($actual.Program.Replace('/', '\'), $Spec.Program.Replace('/', '\'), [StringComparison]::OrdinalIgnoreCase) -and
        $actual.Protocol -in @($Spec.Protocol, $protocolNumber) -and
        $actual.Service -eq 'Any' -and
        $actual.InterfaceType -eq 'Any'
    foreach ($field in @('LocalAddress', 'RemoteAddress', 'LocalPort', 'RemotePort')) {
        if ($actual[$field] -ne 'Any') { $isMatch = $false }
    }
    return [pscustomobject]@{
        Name = $Spec.Name; Exists = $true; IsMatch = $isMatch; Expected = $expected
        Actual = ($actual.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '; '
    }
}

function Sync-AppFirewallRules {
    param([object[]]$Specs)

    $applied = 0
    $completed = [Collections.Generic.List[string]]::new()
    foreach ($spec in $Specs) {
        try {
            $state = Get-AppFirewallState $spec
            if ($state.IsMatch) { continue }
            $parameters = @{
                PolicyStore = 'PersistentStore'; Name = $spec.Name
                Enabled = 'True'; Direction = 'Inbound'; Action = 'Block'; Profile = 'Any'
                Program = $spec.Program; Protocol = $spec.Protocol
                Service = 'Any'; InterfaceType = 'Any'
                LocalAddress = 'Any'; RemoteAddress = 'Any'; LocalPort = 'Any'; RemotePort = 'Any'
                ErrorAction = 'Stop'
            }
            if ($state.Exists) {
                Set-NetFirewallRule @parameters | Out-Null
            } else {
                New-NetFirewallRule @parameters -DisplayName $spec.Desc | Out-Null
            }
            try {
                $verified = Get-AppFirewallState $spec
                if (-not $verified.IsMatch) { throw $verified.Actual }
            } catch {
                throw "本地规则已写入，但回读校验失败: $($spec.Name); $($_.Exception.Message)"
            }
            $applied++
            $completed.Add([string]$spec.Name)
        } catch {
            if ($completed.Count -gt 0) {
                throw "规则 [$($spec.Name)] 同步失败（已完成 $($completed.Count) 条: $($completed -join ', ')）：$($_.Exception.Message)"
            }
            throw
        }
    }
    return $applied
}

function Remove-AppFirewallRules {
    param([string[]]$Names)

    $removed = 0
    foreach ($name in $Names) {
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        try {
            $rules = @(Get-NetFirewallRule -PolicyStore PersistentStore -Name $name -ErrorAction Stop)
        } catch {
            if ($_.CategoryInfo.Category -ne [Management.Automation.ErrorCategory]::ObjectNotFound) { throw }
            $rules = @()
        }
        foreach ($r in $rules) {
            Remove-NetFirewallRule -PolicyStore PersistentStore -Name $r.Name -ErrorAction Stop | Out-Null
            $removed++
        }
    }
    return $removed
}

if ($Task -eq "GetState") {
    if ($null -eq $Spec) { throw "Task 'GetState' 缺少必要的 -Spec 参数。" }
    return (Get-AppFirewallState -Spec $Spec)
}

if ($Task -eq "SyncRules") {
    if ($null -eq $Specs) { throw "Task 'SyncRules' 缺少必要的 -Specs 参数。" }
    return (Sync-AppFirewallRules -Specs $Specs)
}

if ($Task -eq "RemoveRules") {
    if ($null -eq $Names) { throw "Task 'RemoveRules' 缺少必要的 -Names 参数。" }
    return (Remove-AppFirewallRules -Names $Names)
}
