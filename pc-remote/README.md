# Remote control of a Windows PC from the server

Lets the Telegram bot check and fix a Windows PC on the home network, for example one you reach with Parsec:

- `/pc` shows whether the PC is on, since when, and whether the Parsec service runs
- `/parsec` restarts the Parsec service
- `/pcreboot yes` reboots the PC (without `yes` the bot asks for confirmation)
- `/wake` sends a Wake-on-LAN packet (works only when the PC is on a cable; set `PC_MAC`)

## Setup

1. On the server, make a key for the bot:
   `ssh-keygen -t ed25519 -N '' -f /root/.ssh/pc_bot_ed25519 -C home-server-bot`
2. Copy `setup-pc-remote.ps1` to the PC and run it once, with the public key from `/root/.ssh/pc_bot_ed25519.pub`:
   `powershell -ExecutionPolicy Bypass -File setup-pc-remote.ps1 -BotKey "ssh-ed25519 AAAA... home-server-bot"`
   Add `-AdminKey "..."` for a full shell from the server, and `-Lan 10.0.0.0/24` if your network is not `192.168.1.0/24`.
3. In `/etc/home-alert.conf` set `PC_IP` (pin the PC's address in the router) and `PC_SSH_USER` (the Windows user name).

The bot key can run only `status`, `parsec-restart` and `reboot`: anything else is refused by `pc-control.ps1` on the PC.
SSH on the PC accepts keys only, and only from your home network.

Undo: `powershell -ExecutionPolicy Bypass -File setup-pc-remote.ps1 -Remove`
