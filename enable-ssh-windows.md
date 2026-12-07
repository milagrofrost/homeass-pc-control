# Enable OpenSSH Server on Windows (battlenet 10.10.101.104, envy 10.10.101.195)

Run in an elevated PowerShell (Run as administrator) on each machine.

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
Set-Service sshd -StartupType Automatic
Start-Service sshd
```

Confirm the firewall rule exists:

```powershell
Get-NetFirewallRule -Name *ssh* | Select Name, Enabled
```

If nothing comes back, create it:

```powershell
New-NetFirewallRule -Name sshd -DisplayName "OpenSSH Server" -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 -RemoteAddress 10.10.101.0/24
```

Optional: make PowerShell the default SSH shell (use powershell.exe path if no PowerShell 7):

```powershell
New-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" -Name DefaultShell -Value "C:\Program Files\PowerShell\7\pwsh.exe" -PropertyType String -Force
```

Connect from minnie:

```powershell
ssh youruser@envy
ssh youruser@10.10.101.195
```

Key auth for an admin account: put your public key in
`C:\ProgramData\ssh\administrators_authorized_keys`, then:

```powershell
icacls C:\ProgramData\ssh\administrators_authorized_keys /inheritance:r /grant "Administrators:F" "SYSTEM:F"
```

Non-admin users: use `~\.ssh\authorized_keys` instead.
