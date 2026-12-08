Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
[string]$logDir = Join-Path -Path $PSScriptRoot -ChildPath 'logs'
[string]$runDir = Join-Path -Path $PSScriptRoot -ChildPath 'run'
New-Item -ItemType Directory -Path $logDir, $runDir -Force | Out-Null
[bool]$failed = $false
[string]$name = ''
foreach ($name in @('chat', 'embed')) {
    [string]$pidPath = Join-Path -Path $runDir -ChildPath ($name + '.pid')
    if (-not (Test-Path -LiteralPath $pidPath)) { Write-Output "$name PID file missing; left alone"; continue }
    try {
        [object]$record = Get-Content -LiteralPath $pidPath -Raw | ConvertFrom-Json
        if ($null -eq $record -or $null -eq $record.PSObject.Properties['pid'] -or $null -eq $record.PSObject.Properties['start'] -or
            -not $record.pid -or -not $record.start) { throw 'Invalid PID record' }
        [System.Diagnostics.Process]$process = Get-Process -Id ([int]$record.pid) -ErrorAction SilentlyContinue
        if (-not $process) {
            Write-Output "$name process absent; removing stale PID file"
            Remove-Item -LiteralPath $pidPath
            continue
        }
        if ($process.ProcessName -ne 'llama-server' -or $process.StartTime.ToUniversalTime().ToString('o') -ne $record.start) {
            Write-Output "$name PID belongs to a different process; left alone"
            continue
        }
        [int]$stoppedPid = $process.Id
        [int[]]$ports = @(Get-NetTCPConnection -State Listen -OwningProcess $stoppedPid -ErrorAction SilentlyContinue | Select-Object -ExpandProperty LocalPort -Unique)
        if ($ports.Count -eq 0) { $ports = @(if ($name -eq 'chat') { 8081 } else { 8082 }) }
        Stop-Process -Id $process.Id -ErrorAction Stop
        Wait-Process -Id $process.Id -Timeout 10 -ErrorAction Stop
        [datetime]$deadline = (Get-Date).AddSeconds(5)
        [object[]]$listeners = @()
        do {
            $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $ports -ErrorAction SilentlyContinue)
            if ($listeners.Count -eq 0) { break }
            [bool]$newOwner = $false
            [object]$listener = $null
            foreach ($listener in $listeners) {
                if ($listener.OwningProcess -ne $stoppedPid -and (Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue)) { $newOwner = $true; break }
            }
            if ($newOwner -or (Get-Date) -ge $deadline) { break }
            Start-Sleep -Milliseconds 200
        } while ($true)
        if ($listeners.Count -gt 0) { Write-Output "FAIL stop ${name}: port still listening"; $failed = $true; continue }
        Remove-Item -LiteralPath $pidPath
        Write-Output "Stopped $name"
    } catch { Write-Output "FAIL ${name}: $_"; $failed = $true }
}
if ($failed) { exit 1 }
exit 0
