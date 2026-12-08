# Windows llama-server autostart

Install from an elevated PowerShell:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install-autostart.ps1
```

Install does not start the task. It starts at the current user's next logon.
A crashed server is not restarted (no supervisor); the router handles failover. The task only retries the start script itself, up to 3 times at 1-minute intervals.
There is no authentication, and this setup does not set the Tailscale ACL.
The installer's own firewall rule names only the configured router address on
the Tailscale adapter. That is not a guarantee: other enabled inbound allow
rules (for example Tailscale's own `Tailscale-In`) can admit more peers. The
Tailscale ACL is the real access control.

## Tailscale ACL required

Configure the ACL in the Tailscale admin console; this setup does not set it.
Allow only the router to reach this node's ports, for example:

```json
{"action":"accept","src":["<router-host-ip-or-tag>"],"dst":["<this-node>:8081,8082"]}
```

Before installing, the installer looks for other enabled inbound allow rules
that cover TCP 8081 or 8082. By default it stops on a conflict, prints a
`CONFLICT:` line naming each conflicting rule, and installs nothing. Review the
ACL, then rerun with `-AcceptBroadTailnetRule` to proceed; it prints a `WARN`
line per conflicting rule and installs. The Windows rule alone does not
restrict that access.

Check (replace the IP with this machine's current Tailscale IPv4):

```powershell
Get-ScheduledTask llama-server-tailnet
Get-ScheduledTaskInfo llama-server-tailnet
Get-NetTCPConnection -LocalPort 8081,8082 -State Listen
Invoke-WebRequest -UseBasicParsing -Proxy $null http://<tailnet-ip>:8081/health
Invoke-WebRequest -UseBasicParsing -Proxy $null http://<tailnet-ip>:8082/health
```

Logs: `logs\start.log` (startup) and `logs\*.log` (server stdout/stderr).

Stop: `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\stop-llama.ps1`

Remove (elevated): `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install-autostart.ps1 -Remove`
