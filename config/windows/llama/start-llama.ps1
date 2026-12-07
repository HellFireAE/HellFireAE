param(
    [int]$TailscaleTimeoutSec = 300,
    [int]$PollIntervalSec = 5,
    [int]$HealthTimeoutSec = 120,
    [int]$ChatPort = 8081,
    [int]$EmbedPort = 8082,
    [string]$ChatModel = "$env:USERPROFILE\.lmstudio\models\unsloth\gemma-4-12B-it-qat-GGUF\gemma-4-12B-it-qat-UD-Q4_K_XL.gguf",
    [string]$EmbedModel = "$env:USERPROFILE\.lmstudio\models\unsloth\embeddinggemma-2-GGUF\embeddinggemma-2-BF16.gguf"
)

$ErrorActionPreference = 'Stop'
$logDir = Join-Path $PSScriptRoot 'logs'
$runDir = Join-Path $PSScriptRoot 'run'
New-Item -ItemType Directory -Path $logDir, $runDir -Force | Out-Null
$startLog = Join-Path $logDir 'start.log'
$chatFlags = @('-ngl', '99', '-fa', 'on', '-c', '8192', '--device', 'Vulkan0')
$embedFlags = @('--embeddings', '-ngl', '99', '--device', 'Vulkan0')

function Write-Log([string]$Message) {
    $line = '{0} {1}' -f (Get-Date).ToString('o'), $Message
    Add-Content -LiteralPath $startLog -Value $line
    Write-Output $line
}
function Test-Health([string]$Ip, [int]$Port) {
    try {
        $response = Invoke-WebRequest -UseBasicParsing -Proxy $null -Uri "http://${Ip}:${Port}/health" -TimeoutSec 2
        return $response.StatusCode -eq 200
    } catch { return $false }
}
function Test-Owned([int]$ProcessId, [string]$PidPath) {
    try {
        $record = Get-Content -LiteralPath $PidPath -Raw | ConvertFrom-Json
        $process = Get-Process -Id $ProcessId -ErrorAction Stop
        return ($record.pid -eq $ProcessId -and $process.ProcessName -eq 'llama-server' -and
            $process.StartTime.ToUniversalTime().ToString('o') -eq $record.start)
    } catch { return $false }
}

try {
    if ($PollIntervalSec -lt 1 -or $TailscaleTimeoutSec -lt 0 -or $HealthTimeoutSec -lt 0) { throw 'Invalid timeout or poll interval.' }
    $tsCommand = Get-Command tailscale -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $tailscale = if ($tsCommand) { $tsCommand.Source } else { Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe' }
    if (-not (Test-Path -LiteralPath $tailscale -PathType Leaf)) { throw "Tailscale executable missing: $tailscale" }

    $deadline = (Get-Date).AddSeconds($TailscaleTimeoutSec)
    $ip = $null
    do {
        try {
            # PS 5.1 turns native stderr into a terminating error under 'Stop'.
            $previousPreference = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $statusText = & $tailscale status --json 2>$null
                $statusExit = $LASTEXITCODE
                $candidate = & $tailscale ip -4 2>$null | Select-Object -First 1
                $ipExit = $LASTEXITCODE
            } finally { $ErrorActionPreference = $previousPreference }
            $status = [string]::Join([Environment]::NewLine, @($statusText)) | ConvertFrom-Json
            $parsed = $null
            if ($statusExit -eq 0 -and $ipExit -eq 0 -and $status.BackendState -eq 'Running' -and
                [System.Net.IPAddress]::TryParse([string]$candidate, [ref]$parsed) -and
                $parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
                $bytes = $parsed.GetAddressBytes()
                if ($bytes[0] -eq 100 -and $bytes[1] -ge 64 -and $bytes[1] -le 127) { $ip = $parsed.ToString(); break }
            }
        } catch { }
        $remaining = ($deadline - (Get-Date)).TotalSeconds
        if ($remaining -le 0) { break }
        Start-Sleep -Milliseconds ([int][Math]::Min($PollIntervalSec * 1000, [Math]::Ceiling($remaining * 1000)))
    } while ((Get-Date) -le $deadline)
    if (-not $ip) { throw 'Tailscale readiness timed out.' }

    foreach ($model in @($ChatModel, $EmbedModel)) {
        if (-not (Test-Path -LiteralPath $model -PathType Leaf)) { throw "Missing model: $model" }
    }
    $serverCommand = Get-Command llama-server -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $server = if ($serverCommand) { $serverCommand.Source } else { Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages\ggml.llamacpp_Microsoft.Winget.Source_8wekyb3d8bbwe\llama-server.exe' }
    if (-not (Test-Path -LiteralPath $server -PathType Leaf)) { throw "llama-server executable missing: $server" }
    $hash = (Get-FileHash -LiteralPath $server -Algorithm SHA256).Hash
    Write-Log "Tailnet IP: $ip; llama-server: $server; SHA256: $hash"

    if ($ChatPort -eq $EmbedPort) { throw 'Chat and embedding ports must differ.' }
    $servers = @(
        @{ Name = 'chat'; Port = $ChatPort; Model = $ChatModel; Flags = $chatFlags },
        @{ Name = 'embed'; Port = $EmbedPort; Model = $EmbedModel; Flags = $embedFlags }
    )
    # Check both ports before launching either server.
    foreach ($item in $servers) {
        $item.PidPath = Join-Path $runDir ($item.Name + '.pid')
        $listeners = @(Get-NetTCPConnection -LocalPort $item.Port -State Listen -ErrorAction SilentlyContinue)
        if ($listeners.Count -gt 0) {
            if ($listeners.Count -eq 1 -and $listeners[0].LocalAddress -eq $ip -and
                (Test-Owned $listeners[0].OwningProcess $item.PidPath) -and (Test-Health $ip $item.Port)) {
                $item.AlreadyUp = $true
                Write-Log "ALREADY UP $($item.Name)"
            } else { throw "$($item.Name): port conflict on $($item.Port)" }
        } else { $item.AlreadyUp = $false }
    }
    $failed = $false
    foreach ($item in $servers) {
        if ($item.AlreadyUp) { continue }
        $process = $null
        $pidWritten = $false
        try {
            $outLog = Join-Path $logDir ($item.Name + '.out.log')
            $errLog = Join-Path $logDir ($item.Name + '.err.log')
            $arguments = @('-m', ('"' + $item.Model + '"')) + $item.Flags + @('--host', $ip, '--port', [string]$item.Port)
            $process = Start-Process -FilePath $server -ArgumentList $arguments -PassThru -WindowStyle Hidden -RedirectStandardOutput $outLog -RedirectStandardError $errLog
            $record = [ordered]@{ pid = $process.Id; start = $process.StartTime.ToUniversalTime().ToString('o') }
            $record | ConvertTo-Json -Compress | Set-Content -LiteralPath $item.PidPath -Encoding UTF8
            $pidWritten = $true
            $healthDeadline = (Get-Date).AddSeconds($HealthTimeoutSec)
            $healthy = $false
            do {
                if (Test-Health $ip $item.Port) { $healthy = $true; break }
                if (-not (Get-Process -Id $process.Id -ErrorAction SilentlyContinue)) { break }
                $remaining = ($healthDeadline - (Get-Date)).TotalSeconds
                if ($remaining -le 0) { break }
                Start-Sleep -Milliseconds ([int][Math]::Min($PollIntervalSec * 1000, [Math]::Ceiling($remaining * 1000)))
            } while ((Get-Date) -le $healthDeadline)
            if ($healthy) {
                # A 200 only counts if our launched process is alive and owns the listener.
                $process.Refresh()
                $owners = @(Get-NetTCPConnection -LocalPort $item.Port -State Listen -ErrorAction SilentlyContinue |
                    Select-Object -ExpandProperty OwningProcess -Unique)
                if ($process.HasExited -or $owners.Count -ne 1 -or $owners[0] -ne $process.Id) {
                    throw "health answered on port $($item.Port) but not by launched process $($process.Id)"
                }
            }
            if ($healthy) { Write-Log "PASS $($item.Name)" } else { Write-Log "FAIL $($item.Name): health check timed out or process exited"; $failed = $true }
        } catch {
            $launchError = $_
            if ($process) { try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { } }
            if ($pidWritten) { Remove-Item -LiteralPath $item.PidPath -Force -ErrorAction SilentlyContinue }
            Write-Log "FAIL $($item.Name): $launchError"; $failed = $true
        }
    }
    if ($failed) { exit 1 }
    exit 0
} catch {
    Write-Log "FAIL: $_"
    exit 1
}
