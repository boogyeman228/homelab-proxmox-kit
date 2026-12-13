#!/bin/bash
# Installs the host-side scripts and systemd units on the Proxmox host. Run as root from the repo root:
#   bash host/install.sh
# Safe to run again. Existing config files are never overwritten.
set -e
cd "$(dirname "$0")"

install -m 755 bin/battery /usr/local/bin/battery
install -m 755 sbin/*.sh /usr/local/sbin/
install -m 644 systemd/* /etc/systemd/system/
install -m 644 sysctl/*.conf /etc/sysctl.d/
sysctl --system >/dev/null

[ -e /etc/home-alert.conf ] || { install -m 600 etc/home-alert.conf.example /etc/home-alert.conf; echo "-> edit /etc/home-alert.conf (Telegram token, chat id, containers)"; }
[ -e /etc/default/usb-lan-fix ] || echo "-> USB NIC watchdog not enabled. If the host uses a USB LAN adapter: copy etc/usb-lan-fix.example to /etc/default/usb-lan-fix, edit it, then 'systemctl enable --now usb-lan-fix'"

# fail2ban: Telegram message on every ban, /unban from the bot
if command -v fail2ban-client >/dev/null; then
  install -m 644 etc/fail2ban/action.d/home-telegram.conf /etc/fail2ban/action.d/
  install -m 644 etc/fail2ban/filter.d/proxmox.conf /etc/fail2ban/filter.d/
  [ -e /etc/fail2ban/jail.d/home.conf ] || { install -m 644 etc/fail2ban/jail.d/home.conf.example /etc/fail2ban/jail.d/home.conf; systemctl restart fail2ban; }
else
  echo "-> fail2ban is not installed: apt install fail2ban, then run this again"
fi

systemctl daemon-reload
[ -e /etc/default/battery-limit ] || install -m 644 etc/battery-limit.example /etc/default/battery-limit
systemctl enable --now battery-guard.timer battery-limit.timer home-watchdog.timer home-selfheal.timer home-digest.timer home-daily.timer home-bot.service
systemctl enable --now home-thermal.service pct-fstrim.timer
systemctl try-restart home-bot.service   # pick up a newer script on re-runs
# Lenovo IdeaPads: fan to maximum when the CPU is hot
[ -e /sys/bus/platform/devices/VPC2004:00/fan_mode ] && systemctl enable --now home-fan.service
# the Kuma push monitor stays idle until /etc/kuma-push-url exists
systemctl enable --now kuma-power-push.timer
[ -e /etc/default/usb-lan-fix ] && systemctl enable --now usb-lan-fix.service
cat <<'MSG'
Installed. Check: systemctl list-timers | grep -E 'home-|battery|kuma|fstrim'
Optional, see docs/notes.md:
  systemctl enable --now home-blocklist-restore.service home-blocklist.timer   # drop known attackers (ipset)
  systemctl enable --now ts-lan-snat.service ts-lan-snat.timer                 # Tailscale subnet router to the LAN
  systemctl enable --now tailscale-udp-gro.service                             # faster Tailscale exit node
MSG
