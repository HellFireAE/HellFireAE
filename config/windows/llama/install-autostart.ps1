param(
    [switch]$Remove,
    [switch]$AcceptBroadTailnetRule,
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

    [System.Management.Automation.CommandInfo]$serverCommand = Get-Command llama-server -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    [string]$server = if ($serverCommand) { $serverCommand.Source } else { Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Microsoft\WinGet\Packages\ggml.llamacpp_Microsoft.Winget.Source_8wekyb3d8bbwe\llama-server.exe' }
    if (-not (Test-Path -LiteralPath $server -PathType Leaf)) { throw "Missing llama-server: $server" }

    # Ignore rules limited to another executable, a Windows service, or an app
    # package: those do not authorize this unpackaged llama-server process.
    # A program rule is "another executable" only when its file name is not
    # llama-server.exe, whatever its folder: winget exposes the binary through
    # a Links symlink while rules usually name the real Packages path.
    # Unknown filters remain conflicts rather than being treated as safe.
    [object[]]$conflicts = @()
    [object[]]$rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Enabled True -Direction Inbound -Action Allow |
        Where-Object { $_.DisplayName -ne $ruleName })
    [object]$rule = $null
    [object]$filter = $null
    [object]$value = $null
    [string]$part = ''
    foreach ($rule in $rules) {
        # Some Windows app rules expose their package only on the rule itself.
        [object]$familyProperty = $rule.PSObject.Properties['PackageFamilyName']
        [string]$family = if ($familyProperty) { [string]$familyProperty.Value } else { '' }
        if ($family -and $family -ne 'Any' -and $family -ne '*') { continue }
        [object[]]$appFilters = @($rule | Get-NetFirewallApplicationFilter)
        [object[]]$serviceFilters = @($rule | Get-NetFirewallServiceFilter)
        if ($appFilters.Count -eq 1) {
            # Read filter properties through PSObject so a missing property stays strict-mode safe.
            [object]$packageProperty = $appFilters[0].PSObject.Properties['Package']
            [string]$package = if ($packageProperty) { [string]$packageProperty.Value } else { '' }
            if ($package -and $package -ne 'Any' -and $package -ne '*') { continue }
            [object]$programProperty = $appFilters[0].PSObject.Properties['Program']
            [string]$program = if ($programProperty) { [string]$programProperty.Value } else { '' }
            if ($program -eq 'System') { continue }
            if ($program -and $program -ne 'Any') {
                $program = [Environment]::ExpandEnvironmentVariables($program).Trim().Trim('"').Trim()
                # Leaf name by regex: Path.GetFileName throws on invalid characters in .NET Framework.
                [string]$programLeaf = $program -replace '^.*[\\/]', ''
                # Rooted means drive (C:\) or UNC (\\); anything else stays a conflict.
                [bool]$rooted = $program -match '^([A-Za-z]:[\\/]|[\\/]{2})'
                # A '~' in the leaf may be an 8.3 short name for llama-server.exe, so it stays a conflict.
                if ($rooted -and $program -notmatch '[*?]' -and $programLeaf -notmatch '~' -and
                    $programLeaf -notmatch 'llama-server') { continue }
            }
        }
        if ($serviceFilters.Count -eq 1 -and $serviceFilters[0].Service -and $serviceFilters[0].Service -ne 'Any') { continue }
        foreach ($filter in @($rule | Get-NetFirewallPortFilter)) {
            if ([string]$filter.Protocol -notin @('TCP', '6', 'Any', '256')) { continue }
            foreach ($value in @($filter.LocalPort)) {
                foreach ($part in ([string]$value -split ',')) {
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
        [object[]]$uniqueConflicts = @($conflicts | Sort-Object -Property Name -Unique)
        [object]$conflict = $null
        if (-not $AcceptBroadTailnetRule) {
            Write-Output 'FAIL: conflicting inbound allow rules may expose llama-server. Configure a Tailscale ACL; use -AcceptBroadTailnetRule only after reviewing the ACL.'
            foreach ($conflict in $uniqueConflicts) { Write-Output "CONFLICT: $($conflict.DisplayName) ($($conflict.Name))" }
            exit 1
        }
        foreach ($conflict in $uniqueConflicts) { Write-Output "WARN broad rule accepted: $($conflict.DisplayName) ($($conflict.Name))" }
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
