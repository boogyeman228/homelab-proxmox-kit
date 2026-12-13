# homelab-proxmox-kit

Configs and scripts for a small always-on home server: an old laptop running Proxmox VE with
network-wide ad blocking (AdGuard Home), a monitoring stack (Uptime Kuma, Prometheus, Grafana)
and Telegram alerts that do not depend on any single component.

It was built for a laptop on a residential connection behind CGNAT, so nothing here needs
inbound ports. Remote access goes through Tailscale.

## What you get

| Piece | Where | What it does |
|---|---|---|
| AdGuard Home (LXC) | `adguard/` | DNS ad/tracker/malware blocking, optional adult, gambling and scam lists, short local names |
| Monitoring stack (LXC + Docker) | `stack/` | Uptime Kuma, Prometheus, Grafana (provisioned dashboard), Homepage start page, Caddy for `*.home` names |
| Everyday apps (same stack) | `stack/` | Speedtest Tracker (speed history, alerts on slow results via Apprise) |
| Self-heal | `host/sbin/home-selfheal.sh` | Every minute: restarts stopped containers, Docker services, a silent AdGuard, `tailscaled`, the bot, and re-reads the network if the gateway is lost (fixes what a plain reboot breaks); tells Telegram what it did |
| Watchdog | `host/sbin/home-watchdog.sh` | Checks host, containers, stack, protection and per-container backups every 5 minutes, sends Telegram alerts on state changes only |
| Telegram bot | `host/sbin/home-bot.sh`, `home-report.sh` | Ask the server yourself: `/status`, `/battery`, `/system`, `/services`, `/security`, `/ads`, `/check site`, `/backup`, `/report`, `/updates`, `/charge`, `/fan`, `/unban`, `/wake`, `/pc`, `/parsec`, `/pcreboot`. Answers only your chat |
| Protection | `host/sbin/home-security.sh`, `home-blocklist.sh`, `home-f2b-notify.sh`, `host/etc/fail2ban/` | Checks firewalls, SSH keys only, fail2ban, panel allow-list and open ports (`/security`); optional drop list of known attackers; Telegram message on every fail2ban ban |
| Updates | `host/sbin/home-updates.sh` | `/updates` lists what can be updated, `/updates yes` snapshots the containers first, then installs only compatible updates and reports |
| Reports | `host/sbin/home-digest.sh` | Short daily report (Mon-Sat 09:00) and a full weekly report on Sundays: uptime, power, battery health, disks, internet speed, ads blocked, backups, protection, updates |
| Power reporting | `host/sbin/kuma-power-push.sh` | Tells an Uptime Kuma push monitor whether the host is on mains or battery |
| Battery guard | `host/sbin/battery-guard.sh`, `host/bin/battery` | Clean shutdown below 10% on battery, `battery` status command |
| Charge limit | `host/sbin/battery-limit.sh` | Laptop-as-server battery care: charges to 80%, holds, recharges from 75% (configurable, `/charge 70` in Telegram) |
| Cooling profile, fan | `host/sbin/home-control.sh`, `home-fan.sh` | `/fan quiet\|balanced\|performance` (CPU governor, turbo and, on Lenovo IdeaPads, the laptop's thermal mode); fan to maximum from 75 °C on IdeaPads |
| Your PC | `host/sbin/home-control.sh`, `pc-remote/` | `/wake` (Wake-on-LAN), `/pc` (off, asleep or on, Parsec state), `/parsec` and `/pcreboot yes` over a restricted SSH key |
| USB NIC watchdog | `host/sbin/usb-lan-fix.sh` | Re-attaches a USB Ethernet adapter to the bridge when it drops, remounts a USB backup drive after a reset |
| Tailscale helpers | `host/sbin/ts-lan-snat.sh`, `host/systemd/tailscale-udp-gro.service` | Subnet routing to containers that works, faster exit node |
| Housekeeping | `host/sbin/pct-fstrim-all.sh` | Weekly trim of container disks |
| Proxmox notifications | `host/proxmox-telegram-notify.sh` | Sends Proxmox events (failed backups etc.) to Telegram |

```
 router ──┬── Proxmox host (.10)  ── home-watchdog, digest, battery guard, node_exporter
          ├── CT adguard (.11)     ── AdGuard Home
          └── CT monitor (.12)     ── Docker: Caddy, Homepage, Uptime Kuma, Prometheus, Grafana,
                                     Speedtest Tracker, Apprise
 Telegram ◄──► watchdog (direct), reports, command bot; Uptime Kuma, Proxmox notifications
```

The watchdog talks to Telegram on its own on purpose: if Uptime Kuma or the monitor container
dies, you still hear about it.

## Quick start

See [docs/setup.md](docs/setup.md) for the full order. The short version, on the Proxmox host:

```bash
git clone <this repo> && cd homelab-proxmox-kit
bash host/install.sh                    # scripts, systemd units, sysctl tuning
nano /etc/home-alert.conf               # Telegram bot token + chat id
bash host/proxmox-telegram-notify.sh    # route Proxmox notifications to Telegram
```

The monitoring stack goes into the `monitor` container: copy `stack/` to `/opt/stack`, create `.env` from
`.env.example` and run `docker compose up -d`.

## Alerts

[docs/alerts.md](docs/alerts.md) lists every check and its threshold.

## Notes

- Addresses (`192.168.1.x`) and container IDs (`111`, `112`) are examples. The host scripts read them
  from `/etc/home-alert.conf` (add your other containers to `EXTRA_CTS`); the `stack/` and `adguard/` files need a search and replace.
- Hardware quirks (USB NIC, battery conservation mode, CGNAT and Tailscale) are in
  [docs/notes.md](docs/notes.md).
- No secrets live in this repo. Tokens go to `/etc/home-alert.conf` (mode 600) and `stack/.env`, both git-ignored here.

## License

MIT
