param(
    [int]$TailscaleTimeoutSec = 300,
    [int]$PollIntervalSec = 5,
    [int]$HealthTimeoutSec = 120,
    [int]$ChatPort = 8081,
    [int]$EmbedPort = 8082,
    [string]$ChatModel = "$env:USERPROFILE\.lmstudio\models\unsloth\gemma-4-12B-it-qat-GGUF\gemma-4-12B-it-qat-UD-Q4_K_XL.gguf",
    [string]$EmbedModel = "$env:USERPROFILE\.lmstudio\models\unsloth\embeddinggemma-2-GGUF\embeddinggemma-2-BF16.gguf"
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
[string]$logDir = Join-Path -Path $PSScriptRoot -ChildPath 'logs'
[string]$runDir = Join-Path -Path $PSScriptRoot -ChildPath 'run'
New-Item -ItemType Directory -Path $logDir, $runDir -Force | Out-Null
[string]$startLog = Join-Path -Path $logDir -ChildPath 'start.log'
[string[]]$chatFlags = @('-ngl', '99', '-fa', 'on', '-c', '8192', '--device', 'Vulkan0')
[string[]]$embedFlags = @('--embeddings', '-ngl', '99', '--device', 'Vulkan0')

function Write-Log {
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Message)
    [string]$line = '{0} {1}' -f (Get-Date).ToString('o'), $Message
    Add-Content -LiteralPath $startLog -Value $line
    Write-Output $line
}
function Test-Health {
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Ip, [int]$Port)
    try {
        [object]$response = Invoke-WebRequest -UseBasicParsing -Proxy $null -Uri "http://${Ip}:${Port}/health" -TimeoutSec 2
        return $response.StatusCode -eq 200
    } catch { return $false }
}
function Test-Owned {
    [CmdletBinding()]
    [OutputType([bool])]
    param([int]$ProcessId, [string]$PidPath)
    try {
        [object]$record = Get-Content -LiteralPath $PidPath -Raw | ConvertFrom-Json
        if ($null -eq $record -or $null -eq $record.PSObject.Properties['pid'] -or
            $null -eq $record.PSObject.Properties['start']) { return $false }
        [System.Diagnostics.Process]$process = Get-Process -Id $ProcessId -ErrorAction Stop
        return ($record.pid -eq $ProcessId -and $process.ProcessName -eq 'llama-server' -and
            $process.StartTime.ToUniversalTime().ToString('o') -eq $record.start)
    } catch { return $false }
}

try {
    if ($PollIntervalSec -lt 1 -or $TailscaleTimeoutSec -lt 0 -or $HealthTimeoutSec -lt 0) { throw 'Invalid timeout or poll interval.' }
    [System.Management.Automation.CommandInfo]$tsCommand = Get-Command tailscale -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    [string]$tailscale = if ($tsCommand) { $tsCommand.Source } else { Join-Path -Path $env:ProgramFiles -ChildPath 'Tailscale\tailscale.exe' }
    if (-not (Test-Path -LiteralPath $tailscale -PathType Leaf)) { throw "Tailscale executable missing: $tailscale" }

    [datetime]$deadline = (Get-Date).AddSeconds($TailscaleTimeoutSec)
    [string]$ip = $null
    do {
        try {
            # PS 5.1 turns native stderr into a terminating error under 'Stop'.
            [System.Management.Automation.ActionPreference]$previousPreference = $ErrorActionPreference
            [object[]]$statusText = @()
            [int]$statusExit = -1
            [string]$candidate = $null
            [int]$ipExit = -1
            $ErrorActionPreference = 'Continue'
            try {
                $statusText = @(& $tailscale status --json 2>$null)
                $statusExit = $LASTEXITCODE
                $candidate = & $tailscale ip -4 2>$null | Select-Object -First 1
                $ipExit = $LASTEXITCODE
            } finally { $ErrorActionPreference = $previousPreference }
            [object]$status = [string]::Join([Environment]::NewLine, @($statusText)) | ConvertFrom-Json
            [string]$backendState = ''
            if ($null -ne $status -and $null -ne $status.PSObject.Properties['BackendState']) { $backendState = [string]$status.BackendState }
            [System.Net.IPAddress]$parsed = $null
            if ($statusExit -eq 0 -and $ipExit -eq 0 -and $backendState -eq 'Running' -and
                [System.Net.IPAddress]::TryParse([string]$candidate, [ref]$parsed) -and
                $parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                [byte[]]$bytes = $parsed.GetAddressBytes()
                if ($bytes[0] -eq 100 -and $bytes[1] -ge 64 -and $bytes[1] -le 127) { $ip = $parsed.ToString(); break }
            }
        } catch {
            # Not ready yet (native call or JSON parse failed): keep polling until the deadline.
            Write-Verbose "Tailscale not ready: $_"
        }
        [double]$remaining = ($deadline - (Get-Date)).TotalSeconds
        if ($remaining -le 0) { break }
        Start-Sleep -Milliseconds ([int][Math]::Min($PollIntervalSec * 1000, [Math]::Ceiling($remaining * 1000)))
    } while ((Get-Date) -le $deadline)
    if (-not $ip) { throw 'Tailscale readiness timed out.' }

    [string]$model = ''
    foreach ($model in @($ChatModel, $EmbedModel)) {
        if (-not (Test-Path -LiteralPath $model -PathType Leaf)) { throw "Missing model: $model" }
    }
    [System.Management.Automation.CommandInfo]$serverCommand = Get-Command llama-server -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    [string]$server = if ($serverCommand) { $serverCommand.Source } else { Join-Path -Path $env:LOCALAPPDATA -ChildPath 'Microsoft\WinGet\Packages\ggml.llamacpp_Microsoft.Winget.Source_8wekyb3d8bbwe\llama-server.exe' }
    if (-not (Test-Path -LiteralPath $server -PathType Leaf)) { throw "llama-server executable missing: $server" }
    [string]$hash = (Get-FileHash -LiteralPath $server -Algorithm SHA256).Hash
    Write-Log "Tailnet IP: $ip; llama-server: $server; SHA256: $hash"

    if ($ChatPort -eq $EmbedPort) { throw 'Chat and embedding ports must differ.' }
    [hashtable[]]$servers = @(
        @{ Name = 'chat'; Port = $ChatPort; Model = $ChatModel; Flags = $chatFlags },
        @{ Name = 'embed'; Port = $EmbedPort; Model = $EmbedModel; Flags = $embedFlags }
    )
    # Check both ports before launching either server.
    [hashtable]$item = @{}
    foreach ($item in $servers) {
        $item.PidPath = Join-Path -Path $runDir -ChildPath ($item.Name + '.pid')
        [object[]]$listeners = @(Get-NetTCPConnection -LocalPort $item.Port -State Listen -ErrorAction SilentlyContinue)
        if ($listeners.Count -gt 0) {
            if ($listeners.Count -eq 1 -and $listeners[0].LocalAddress -eq $ip -and
                (Test-Owned -ProcessId $listeners[0].OwningProcess -PidPath $item.PidPath) -and (Test-Health -Ip $ip -Port $item.Port)) {
                $item.AlreadyUp = $true
                Write-Log "ALREADY UP $($item.Name)"
            } else { throw "$($item.Name): port conflict on $($item.Port)" }
        } else { $item.AlreadyUp = $false }
    }
    [bool]$failed = $false
    foreach ($item in $servers) {
        if ($item.AlreadyUp) { continue }
        [System.Diagnostics.Process]$process = $null
        [bool]$pidWritten = $false
        try {
            [string]$outLog = Join-Path -Path $logDir -ChildPath ($item.Name + '.out.log')
            [string]$errLog = Join-Path -Path $logDir -ChildPath ($item.Name + '.err.log')
            [string[]]$arguments = @('-m', ('"' + $item.Model + '"')) + $item.Flags + @('--host', $ip, '--port', [string]$item.Port)
            $process = Start-Process -FilePath $server -ArgumentList $arguments -PassThru -WindowStyle Hidden -RedirectStandardOutput $outLog -RedirectStandardError $errLog
            [System.Collections.Specialized.OrderedDictionary]$record = [ordered]@{ pid = $process.Id; start = $process.StartTime.ToUniversalTime().ToString('o') }
            $record | ConvertTo-Json -Compress | Set-Content -LiteralPath $item.PidPath -Encoding UTF8
            $pidWritten = $true
            [datetime]$healthDeadline = (Get-Date).AddSeconds($HealthTimeoutSec)
            [bool]$healthy = $false
            do {
                if (Test-Health -Ip $ip -Port $item.Port) { $healthy = $true; break }
                if (-not (Get-Process -Id $process.Id -ErrorAction SilentlyContinue)) { break }
                [double]$remaining = ($healthDeadline - (Get-Date)).TotalSeconds
                if ($remaining -le 0) { break }
                Start-Sleep -Milliseconds ([int][Math]::Min($PollIntervalSec * 1000, [Math]::Ceiling($remaining * 1000)))
            } while ((Get-Date) -le $healthDeadline)
            if ($healthy) {
                # A 200 only counts if our launched process is alive and owns the listener.
                $process.Refresh()
                [object[]]$owners = @(Get-NetTCPConnection -LocalPort $item.Port -State Listen -ErrorAction SilentlyContinue |
                    Select-Object -ExpandProperty OwningProcess -Unique)
                if ($process.HasExited -or $owners.Count -ne 1 -or $owners[0] -ne $process.Id) {
                    throw "health answered on port $($item.Port) but not by launched process $($process.Id)"
                }
            }
            if (-not $healthy) { throw 'health check timed out or process exited' }
            Write-Log "PASS $($item.Name)"
        } catch {
            [System.Management.Automation.ErrorRecord]$launchError = $_
            [bool]$processStopped = $null -eq $process
            if ($process) {
                try {
                    $process.Refresh()
                    if (-not $process.HasExited) {
                        $process.Kill()
                        if (-not $process.WaitForExit(10000)) { throw 'Process did not exit within 10 seconds.' }
                    }
                    $processStopped = $true
                } catch { Write-Log "FAIL $($item.Name): cleanup failed: $_" }
            }
            if ($pidWritten -and $processStopped) { Remove-Item -LiteralPath $item.PidPath -Force -ErrorAction SilentlyContinue }
            Write-Log "FAIL $($item.Name): $launchError"; $failed = $true
        }
    }
    if ($failed) { exit 1 }
    exit 0
} catch {
    Write-Log "FAIL: $_"
    exit 1
}
