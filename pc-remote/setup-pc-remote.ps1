# Sets up remote access to this Windows PC from the home server over SSH, for the bot's /pc, /parsec and /pcreboot.
# Run once as the PC's (administrator) user:
#   powershell -ExecutionPolicy Bypass -File setup-pc-remote.ps1 -BotKey "ssh-ed25519 AAAA... home-server-bot" [-AdminKey "ssh-ed25519 ..."] [-Lan 192.168.1.0/24]
# (it asks for administrator rights itself). Make the keys on the server first:
#   ssh-keygen -t ed25519 -N '' -f /root/.ssh/pc_bot_ed25519 -C home-server-bot     (and pc_admin_ed25519 if you want a full shell)
#
# What it does:
#  1. installs the Windows OpenSSH server and starts it automatically with Windows
#  2. allows only key login (no passwords) and only from the home network (-Lan)
#  3. adds the server's keys:
#       - "bot":   can ONLY run the commands from pc-control.ps1 (status, parsec-restart, reboot)
#       - "admin": optional, full shell, used by hand from the server
#  4. nothing else on the PC is changed; undo: powershell -File setup-pc-remote.ps1 -Remove

param([switch]$Remove, [string]$BotKey = '', [string]$AdminKey = '', [string]$Lan = '192.168.1.0/24')

$ErrorActionPreference = 'Stop'
$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Asking for administrator rights (confirm the Windows prompt)...'
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    if ($Remove) { $a += '-Remove' } else { $a += @('-BotKey', "`"$BotKey`"", '-AdminKey', "`"$AdminKey`"", '-Lan', $Lan) }
    Start-Process powershell -Verb RunAs -ArgumentList $a
    exit
}

$ssh  = Join-Path $env:ProgramData 'ssh'
$log  = Join-Path $env:ProgramData 'ssh\setup-pc-remote.log'
$rule = 'Home server SSH (LAN only)'
New-Item -ItemType Directory -Force $ssh | Out-Null
Start-Transcript -Path $log -Force | Out-Null

try {
    if ($Remove) {
        Stop-Service sshd -ErrorAction SilentlyContinue
        Set-Service sshd -StartupType Disabled -ErrorAction SilentlyContinue
        Remove-NetFirewallRule -DisplayName $rule -ErrorAction SilentlyContinue
        Remove-Item "$ssh\administrators_authorized_keys", "$ssh\pc-control.ps1" -Force -ErrorAction SilentlyContinue
        Write-Host 'REMOVED: sshd stopped and disabled, keys and firewall rule deleted.'
        return
    }

    if (-not $BotKey.StartsWith('ssh-')) { throw 'Give the bot key: -BotKey "ssh-ed25519 AAAA... home-server-bot"' }

    # 1. OpenSSH server
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
    if ($cap.State -ne 'Installed') {
        Write-Host 'Installing OpenSSH server (needs internet, up to a few minutes)...'
        Add-WindowsCapability -Online -Name $cap.Name | Out-Null
    }
    Set-Service sshd -StartupType Automatic
    Start-Service sshd          # first start creates the default sshd_config
    Stop-Service sshd

    # 2. config: keys only
    $cfgPath = Join-Path $ssh 'sshd_config'
    $cfg = Get-Content $cfgPath -Raw
    $cfg = [regex]::Replace($cfg, '(?m)^\s*#?\s*PasswordAuthentication\s+.*$', 'PasswordAuthentication no')
    $cfg = [regex]::Replace($cfg, '(?m)^\s*#?\s*PubkeyAuthentication\s+.*$', 'PubkeyAuthentication yes')
    Set-Content -Path $cfgPath -Value $cfg -Encoding ascii

    # 3. keys (this PC's account is an administrator, so sshd reads administrators_authorized_keys)
    $forced = 'restrict,command="powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:/ProgramData/ssh/pc-control.ps1" '
    $keys = @(($forced + $BotKey)); if ($AdminKey.StartsWith('ssh-')) { $keys = @($AdminKey) + $keys }
    $keys = $keys -join "`r`n"
    $akPath = Join-Path $ssh 'administrators_authorized_keys'
    Set-Content -Path $akPath -Value $keys -Encoding ascii
    icacls $akPath /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F' | Out-Null

    # the only things the bot key may do
    $ctl = @'
$c = "$env:SSH_ORIGINAL_COMMAND".Trim().ToLower()
switch ($c) {
  'status' {
    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
    $p = Get-Service Parsec -ErrorAction SilentlyContinue
    "up since $boot; Parsec service: $($p.Status)"
  }
  'parsec-restart' {
    Restart-Service Parsec -Force
    Start-Sleep 3
    "Parsec service: $((Get-Service Parsec).Status)"
  }
  'reboot' {
    shutdown.exe /r /t 5 /c "Reboot requested from the home server"
    'rebooting in 5 s'
  }
  default { "allowed: status, parsec-restart, reboot (got: '$c')" }
}
'@
    Set-Content -Path (Join-Path $ssh 'pc-control.ps1') -Value $ctl -Encoding ascii

    # 4. firewall: LAN only (replaces the default rule that is open to everyone)
    Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    Remove-NetFirewallRule -DisplayName $rule -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName $rule -Direction Inbound -Protocol TCP -LocalPort 22 `
        -RemoteAddress $Lan -Action Allow -Profile Any | Out-Null

    # PowerShell as the shell for the admin key
    New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null
    New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -PropertyType String -Force `
        -Value 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' | Out-Null

    Start-Service sshd
    sc.exe failure sshd reset= 86400 actions= restart/5000/restart/5000/restart/5000 | Out-Null

    Write-Host ''
    Write-Host ('DONE. sshd: {0}, startup: {1}' -f (Get-Service sshd).Status, (Get-Service sshd).StartType)
    Write-Host 'The server can now connect: ssh -i /root/.ssh/pc_bot_ed25519 <user>@<this PC> status'
}
catch {
    Write-Host ('ERROR: ' + $_.Exception.Message) -ForegroundColor Red
}
finally {
    Stop-Transcript | Out-Null
    Read-Host 'Press Enter to close'
}
