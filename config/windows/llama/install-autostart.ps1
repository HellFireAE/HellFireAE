param(
    [switch]$Remove,
    [string]$RouterAddress = '100.72.222.45'
)

$ErrorActionPreference = 'Stop'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Output 'Administrator privileges are required. Open an elevated PowerShell and run this script again.'
    exit 1
}
$taskName = 'llama-server-tailnet'
$ruleName = 'llama-server tailnet'

try {
    if ($Remove) {
        if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        }
        $ownRules = @(Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)
        if ($ownRules.Count -gt 0) { $ownRules | Remove-NetFirewallRule }
        $taskGone = -not (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)
        $ruleGone = @(Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue).Count -eq 0
        Write-Output "Task gone: $taskGone"
        Write-Output "Firewall rule gone: $ruleGone"
        if (-not $taskGone -or -not $ruleGone) { exit 1 }
        exit 0
    }

    $routerIp = $null
    if (-not [Net.IPAddress]::TryParse($RouterAddress, [ref]$routerIp) -or
        $routerIp.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
        throw 'RouterAddress must be a single IPv4 address.'
    }
    $adapter = @(Get-NetAdapter -Name 'Tailscale' -ErrorAction SilentlyContinue)
    if ($adapter.Count -ne 1) { throw "Expected one network adapter named Tailscale; found $($adapter.Count)." }
    $adapterAlias = $adapter[0].Name
    $startScript = Join-Path $PSScriptRoot 'start-llama.ps1'
    if (-not (Test-Path -LiteralPath $startScript -PathType Leaf)) { throw "Missing script: $startScript" }

    # Any enabled inbound allow rule whose TCP local-port filter covers either port
    # can widen access, even when its other filters are restrictive.
    $conflicts = @()
    $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Enabled True -Direction Inbound -Action Allow |
        Where-Object { $_.DisplayName -ne $ruleName })
    foreach ($rule in $rules) {
        foreach ($filter in @($rule | Get-NetFirewallPortFilter)) {
            if ([string]$filter.Protocol -notin @('TCP', '6', 'Any', '256')) { continue }
            foreach ($value in @($filter.LocalPort)) {
                foreach ($part in ([string]$value -split ',')) {
                    $port = $part.Trim()
                    $covers = $port -eq 'Any' -or $port -eq '*'
                    if ($port -match '^\d+$') { $covers = [int]$port -in @(8081, 8082) }
                    if ($port -match '^(\d+)-(\d+)$') {
                        $low = [int]$Matches[1]; $high = [int]$Matches[2]
                        $covers = ($low -le 8081 -and $high -ge 8081) -or ($low -le 8082 -and $high -ge 8082)
                    }
                    if ($covers) { $conflicts += $rule; break }
                }
            }
        }
    }
    if ($conflicts.Count -gt 0) {
        Write-Output 'FAIL: other enabled inbound allow rules cover port 8081 or 8082:'
        $conflicts | Sort-Object Name -Unique | Select-Object Name, DisplayName, Profile, Enabled, Direction, Action | Format-Table -AutoSize | Out-String | Write-Output
        exit 1
    }

    $user = "$env:USERDOMAIN\$env:USERNAME"
    $arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $startScript
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $taskPrincipal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

    $ownRules = @(Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)
    if ($ownRules.Count -gt 0) { $ownRules | Remove-NetFirewallRule }
    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort 8081,8082 -RemoteAddress $routerIp.ToString() -InterfaceAlias $adapterAlias -Action Allow | Out-Null
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $taskPrincipal -Settings $settings -Force | Out-Null
    Write-Output "Installed task '$taskName' and firewall rule '$ruleName' for $routerIp on $adapterAlias. Task not started."
    exit 0
} catch {
    Write-Output "FAIL: $_"
    exit 1
}
