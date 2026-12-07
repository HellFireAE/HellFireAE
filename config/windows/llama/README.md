# Windows llama-server autostart

Install from an elevated PowerShell:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install-autostart.ps1
```

Install does not start the task. It starts at the current user's next logon.
The servers are not restarted after a crash; the router handles failover.
There is no authentication, and this setup does not set the Tailscale ACL.
The firewall rule permits only the configured router address over Tailscale.

## Tailscale ACL required

Configure the ACL in the Tailscale admin console; this setup does not set it.
Allow only the router to reach this node's ports, for example:

{"action":"accept","src":["<router-host-ip-or-tag>"],"dst":["<this-node>:8081,8082"]}

If a broad Tailscale rule exists, review the ACL, then explicitly install with
`-AcceptBroadTailnetRule`. The Windows rule alone does not restrict that access.

Check:

```powershell
Get-ScheduledTask llama-server-tailnet
Get-ScheduledTaskInfo llama-server-tailnet
Get-NetTCPConnection -LocalPort 8081,8082 -State Listen
```

Logs: `logs\start.log` (startup) and `logs\*.log` (server stdout/stderr).

Stop: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\stop-llama.ps1`

Remove (elevated): `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install-autostart.ps1 -Remove`
