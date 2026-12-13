# Notes and quirks

## USB Ethernet adapter

A laptop has one Wi-Fi card and no spare NIC, so a USB 3 gigabit adapter (Realtek RTL8153) carries all traffic via
the `vmbr0` bridge.

- The Proxmox installer may bridge the Wi-Fi interface instead. Move `bridge-ports` to the USB NIC in
  `/etc/network/interfaces`.
- USB NICs sometimes do not show up after boot or vanish after a power glitch. `usb-lan-fix` checks every 15 seconds,
  resets the xhci controller (three quick tries, then every 5 minutes) and runs `ifreload -a` if the NIC is not on the
  bridge. Nothing is reset in the first 90 s after boot: the adapter can take 20-40 s to appear, and an early reset also
  drops other USB devices, such as a backup drive (`USB_MNT` in the config gets it remounted). Configure it in
  `/etc/default/usb-lan-fix` (`etc/usb-lan-fix.example`).
- `tailscale-udp-gro.service` runs `ethtool -K vmbr0 rx-udp-gro-forwarding on rx-gro-list off`, which makes Tailscale
  exit-node traffic faster.

## Battery

Lenovo IdeaPad laptops expose `conservation_mode` (`/sys/bus/platform/drivers/ideapad_acpi/VPC2004:00/`). With it
on, the battery sits around 60%, which is kinder to a laptop that stays plugged in for years. `battery` prints
charge, health, cycles and whether conservation mode is on. `battery-guard` shuts the machine down cleanly under
10% on battery.

## Network tuning

`host/sysctl/98-net-speed.conf` enables BBR with `fq`. `99-tailscale.conf` turns on IP forwarding for the Tailscale
subnet-router / exit-node role.

## CGNAT and Tailscale

If the ISP puts you behind carrier-grade NAT, port forwarding is impossible. Tailscale works anyway; outside the
house traffic may be relayed (DERP), which is slower, especially when using the server as an exit node.

Advertise the AdGuard address as a route and set it as the tailnet DNS server (with "override local DNS") so
phones keep ad blocking away from home. Disable key expiry for the server in the Tailscale admin console.

When the host advertises the home subnet, containers on the bridge may answer Tailscale clients through the router
instead of the host, and the replies get lost. `ts-lan-snat.service` (with a timer that re-adds the rule after a
firewall reload) rewrites the source of that traffic to the host's LAN address (`HOST_IP`, `LAN_CIDR`).

With a public IP the same applies: forward no ports, Tailscale is enough for remote access.

## Protection

`home-security.sh` checks the layers every 5 minutes (through the watchdog) and `/security` shows them:

- Proxmox firewall on for the host and for every container in the config (`firewall=1` on `net0`)
- SSH by key only (`PasswordAuthentication no`)
- fail2ban for SSH and the Proxmox panel (`etc/fail2ban/`), with a Telegram message on every ban and `/unban` in the bot
- the panel answers only the home network and Tailscale (`ALLOW_FROM` in `/etc/default/pveproxy`)
- optional `home-blocklist.sh`: drops known scanners and attackers (Spamhaus DROP, DShield, blocklist.de, CINS Army)
  in the raw table before they reach anything, refreshed every 6 hours; your LAN, Tailscale and your own public IP are
  never added. It can also rate-limit new connections to a forwarded torrent port (`TORRENT_IP`, `TORRENT_PORT`).
- no unexpected listening ports on the host (`EXPECTED_PORTS`)

It also writes `home_security_*` metrics for node_exporter's textfile collector, for a tile on the start page.

## Updates

Containers get unattended security upgrades. The Docker images tagged `latest` (Kuma, Grafana, Homepage, Apprise) are pulled by a weekly job
inside the monitor container. Speedtest Tracker is pinned to a version on purpose: bump the tag by hand after reading the release notes.

Everything else goes through `home-updates.sh`: `/updates` lists what can be updated, `/updates yes` snapshots every
container first, then installs packages of the same Debian/Proxmox release, a same-major AdGuard Home (rolled back if DNS
stops answering) and fresh Docker images, and reports the result. Major upgrades stay manual. A bad update is undone with
Proxmox → CT → Snapshots → `before_updates_<date>` → Rollback.

`pct-fstrim.timer` trims every running container's disk weekly so the thin pool gets freed space back.

## Ceph on one node

Proxmox offers to install Ceph, but on a single laptop with one disk it does nothing useful: Ceph needs at least
three nodes (or three OSD disks) and a disk of its own for each OSD. Installed anyway, the monitor and manager
take about 400 MB of RAM, and the default `ceph-*` enterprise repository breaks `apt update` without a
subscription. Use `local-lvm` for disks and a USB drive or NAS for backups instead.
