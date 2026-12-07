param(
    [switch]$Remove,
    [string]$RouterAddress = '100.72.222.45'
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
[System.Security.Principal.WindowsIdentity]$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
[System.Security.Principal.WindowsPrincipal]$principal = New-Object -TypeName Security.Principal.WindowsPrincipal -ArgumentList $identity
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Output 'Administrator privileges are required. Open an elevated PowerShell and run this script again.'
    exit 1
}
[string]$taskName = 'llama-server-tailnet'
[string]$ruleName = 'llama-server tailnet'

try {
    if ($Remove) {
        if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        }
        [object[]]$ownRules = @(Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)
        if ($ownRules.Count -gt 0) { $ownRules | Remove-NetFirewallRule }
        [bool]$taskGone = -not (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)
        [bool]$ruleGone = @(Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue).Count -eq 0
        Write-Output "Task gone: $taskGone"
        Write-Output "Firewall rule gone: $ruleGone"
        if (-not $taskGone -or -not $ruleGone) { exit 1 }
        exit 0
    }

    [System.Net.IPAddress]$routerIp = $null
    # Strict dotted quad first: TryParse alone accepts short forms, hex and surrounding whitespace.
    if ($RouterAddress -cnotmatch '^[0-9]{1,3}(\.[0-9]{1,3}){3}\z' -or
        -not [Net.IPAddress]::TryParse($RouterAddress, [ref]$routerIp) -or
        $routerIp.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
        throw 'RouterAddress must be a single IPv4 address.'
    }
    # Numeric check on the IPv4 bytes: only 100.64.0.0/10 (Tailscale CGNAT) is allowed.
    [byte[]]$routerBytes = $routerIp.GetAddressBytes()
    [bool]$inTailnetRange = $routerBytes[0] -eq 100 -and $routerBytes[1] -ge 64 -and $routerBytes[1] -le 127
    if ($routerBytes[0] -eq 0 -or $routerBytes[0] -eq 127 -or -not $inTailnetRange) {
        Write-Output "FAIL: RouterAddress $RouterAddress is not allowed. Use a Tailscale address in 100.64.0.0/10; 0.0.0.0, loopback and other ranges are rejected."
        exit 1
    }
    [object[]]$adapter = @(Get-NetAdapter -Name 'Tailscale' -ErrorAction SilentlyContinue)
    if ($adapter.Count -ne 1) { throw "Expected one network adapter named Tailscale; found $($adapter.Count)." }
    [string]$adapterAlias = $adapter[0].Name
    [string]$startScript = Join-Path -Path $PSScriptRoot -ChildPath 'start-llama.ps1'
    if (-not (Test-Path -LiteralPath $startScript -PathType Leaf)) { throw "Missing script: $startScript" }

    # Any enabled inbound allow rule whose TCP local-port filter covers either port
    # can widen access, even when its other filters are restrictive.
    [object[]]$conflicts = @()
    [object[]]$rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Enabled True -Direction Inbound -Action Allow |
        Where-Object { $_.DisplayName -ne $ruleName })
    foreach ([object]$rule in $rules) {
        foreach ([object]$filter in @($rule | Get-NetFirewallPortFilter)) {
            if ([string]$filter.Protocol -notin @('TCP', '6', 'Any', '256')) { continue }
            foreach ([object]$value in @($filter.LocalPort)) {
                foreach ([string]$part in ([string]$value -split ',')) {
                    [string]$port = $part.Trim()
                    [bool]$covers = $port -eq 'Any' -or $port -eq '*'
                    if ($port -match '^\d+$') { $covers = [int]$port -in @(8081, 8082) }
                    if ($port -match '^(\d+)-(\d+)$') {
                        [int]$low = [int]$Matches[1]; [int]$high = [int]$Matches[2]
                        $covers = ($low -le 8081 -and $high -ge 8081) -or ($low -le 8082 -and $high -ge 8082)
                    }
                    if ($covers) { $conflicts += $rule; break }
                }
            }
        }
    }
    if ($conflicts.Count -gt 0) {
        Write-Output 'FAIL: other enabled inbound allow rules cover port 8081 or 8082:'
        $conflicts | Sort-Object -Property Name -Unique | Select-Object -Property Name, DisplayName, Profile, Enabled, Direction, Action | Format-Table -AutoSize | Out-String | Write-Output
        exit 1
    }

    [string]$user = "$env:USERDOMAIN\$env:USERNAME"
    [string]$arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $startScript
    [Microsoft.Management.Infrastructure.CimInstance]$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arguments
    [Microsoft.Management.Infrastructure.CimInstance]$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    [Microsoft.Management.Infrastructure.CimInstance]$taskPrincipal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    [Microsoft.Management.Infrastructure.CimInstance]$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $taskPrincipal -Settings $settings -Force | Out-Null
    # Update an existing rule in place (its port, address and interface filters); create only when missing.
    [object[]]$ownRules = @(Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue)
    if ($ownRules.Count -gt 0) {
        $ownRules | Set-NetFirewallRule -Enabled True -Direction Inbound -Action Allow
        $ownRules | Get-NetFirewallPortFilter | Set-NetFirewallPortFilter -Protocol TCP -LocalPort 8081,8082
        $ownRules | Get-NetFirewallAddressFilter | Set-NetFirewallAddressFilter -RemoteAddress $routerIp.ToString()
        $ownRules | Get-NetFirewallInterfaceFilter | Set-NetFirewallInterfaceFilter -InterfaceAlias $adapterAlias
    } else {
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP -LocalPort 8081,8082 -RemoteAddress $routerIp.ToString() -InterfaceAlias $adapterAlias -Action Allow | Out-Null
    }
    Write-Output "Installed task '$taskName' and firewall rule '$ruleName' for $routerIp on $adapterAlias. Task not started."
    exit 0
} catch {
    Write-Output "FAIL: $_"
    exit 1
}
