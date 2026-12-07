# Windows llama-server autostart

Install from an elevated PowerShell:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install-autostart.ps1
```

Install does not start the task. It starts at the current user's next logon.
The servers are not restarted after a crash; the router handles failover.
There is no authentication, and this setup does not set the Tailscale ACL.
The firewall rule permits only the configured router address over Tailscale.

Check (replace the IP with this machine's current Tailscale IPv4):

```powershell
Get-ScheduledTask llama-server-tailnet
Get-ScheduledTaskInfo llama-server-tailnet
Get-NetTCPConnection -LocalPort 8081,8082 -State Listen
Invoke-WebRequest -UseBasicParsing -Proxy $null http://<tailnet-ip>:8081/health
Invoke-WebRequest -UseBasicParsing -Proxy $null http://<tailnet-ip>:8082/health
```

Logs: `logs\start.log` (startup) and `logs\*.log` (server stdout/stderr).

Stop the servers:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\stop-llama.ps1
```

Remove the task and firewall rule from an elevated PowerShell:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install-autostart.ps1 -Remove
```
