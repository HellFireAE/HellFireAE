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
        Stop-Process -Id $process.Id -ErrorAction Stop
        Wait-Process -Id $process.Id -Timeout 10 -ErrorAction Stop
        Remove-Item -LiteralPath $pidPath
        Write-Output "Stopped $name"
    } catch { Write-Output "FAIL ${name}: $_"; $failed = $true }
}
if ($failed) { exit 1 }
exit 0
