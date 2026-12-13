#!/bin/bash
# Protection self-check of the home server.
#   home-security.sh text     -> full report for the Telegram bot (/security)
#   home-security.sh summary  -> one line for the weekly report
#   home-security.sh check    -> refreshes the metrics file and prints one line per weakened layer
#                                (nothing when every layer holds); called by home-watchdog every 5 min
# Metrics: /var/lib/prometheus/node-exporter/home_security.prom (node-exporter textfile, shown on the start page)
. /etc/home-alert.conf 2>/dev/null
L() { if [ "${HOME_LANG:-en}" = ru ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }
CTS="${ADGUARD_CT:-111} ${MONITOR_CT:-112} $EXTRA_CTS"   # containers whose firewall must be on
PROM=/var/lib/prometheus/node-exporter/home_security.prom
# Ports the host is expected to listen on (anything else gets reported):
# 22 SSH, 8006 panel, 3128 SPICE (firewalled; Proxmox may restart it after reboot), 9100 node-exporter, 41641 Tailscale
EXPECTED_PORTS=${EXPECTED_PORTS:-"22 8006 3128 9100 41641"}

fw_host() { systemctl is-active --quiet pve-firewall && grep -qE '^enable:[[:space:]]*1' /etc/pve/firewall/cluster.fw 2>/dev/null && iptables -S PVEFW-HOST-IN >/dev/null 2>&1; }
fw_ct() { grep -qE '^enable:[[:space:]]*1' "/etc/pve/firewall/$1.fw" 2>/dev/null && grep -qE '^net0:.*firewall=1' "/etc/pve/lxc/$1.conf" 2>/dev/null; }
ssh_keys() { sshd -T 2>/dev/null | grep -qix 'passwordauthentication no'; }
f2b_up() { systemctl is-active --quiet fail2ban; }
blocklist_ok() {  # attacker list loaded, rule in place, list refreshed within 2 days
  local n; n=$(ipset list home-block -t 2>/dev/null | awk '/entries/ {print $NF}')
  [ "${n:-0}" -ge 1000 ] && iptables -t raw -S PREROUTING 2>/dev/null | grep -q home-blocklist && [ -n "$(find /var/lib/home-blocklist/list.txt -mmin -2880 2>/dev/null)" ]
}
panel_acl() { grep -qE '^ALLOW_FROM=' /etc/default/pveproxy 2>/dev/null; }

f2b_count() {  # f2b_count "Currently banned" | "Total banned"
  local n=0 j c
  for j in sshd proxmox; do
    c=$(fail2ban-client status "$j" 2>/dev/null | grep "$1" | tr -dc 0-9)
    n=$(( n + ${c:-0} ))
  done
  echo "$n"
}
f2b_list() {
  local j
  for j in sshd proxmox; do fail2ban-client status "$j" 2>/dev/null | sed -n 's/.*Banned IP list:[[:space:]]*//p'; done | tr ' ' '\n' | grep . | sort -u | paste -sd' ' -
}
unexpected_ports() {  # sockets reachable from the network that are not on the list (tailscaled uses random ports on its own interface)
  # TCP listeners: any unknown port counts at once. UDP in the ephemeral range: programs open such sockets
  # for a few seconds for outgoing requests (DNS, STUN), so it counts only if it stays open 4+ minutes.
  local st=/run/home-security.udp-seen now lo hi p first
  now=$(date +%s)
  read -r lo hi < /proc/sys/net/ipv4/ip_local_port_range
  touch "$st"
  {
    ss -tlnH 2>/dev/null | awk '{print "tcp", $4}'
    ss -ulnH 2>/dev/null | awk '{print "udp", $4}'
  } | grep -vE ' (127\.|\[::1\])' | grep -v '%tailscale0' | sed -E 's/^(tcp|udp) .*:([0-9]+)$/\1 \2/' | sort -u > "$st.cur"
  : > "$st.new"
  while read -r proto p; do
    case " $EXPECTED_PORTS " in *" $p "*) continue ;; esac
    if [ "$proto" = udp ] && [ "$p" -ge "$lo" ] && [ "$p" -le "$hi" ]; then
      first=$(awk -v p="$p" '$1==p{print $2}' "$st" | head -1)
      [ -z "$first" ] && first=$now
      echo "$p $first" >> "$st.new"
      [ $((now - first)) -ge 240 ] && printf '%s ' "$p"
    else
      printf '%s ' "$p"
    fi
  done < "$st.cur"
  mv -f "$st.new" "$st"
}
newest_kernel() { ls /boot/vmlinuz-* 2>/dev/null | sort -V | tail -1 | sed 's#.*/vmlinuz-##'; }
reboot_needed() { [ "$(newest_kernel)" != "$(uname -r)" ]; }
backup_age() { local n; n=$(ls -t /var/lib/vz/dump/*.zst 2>/dev/null | head -1); if [ -n "$n" ]; then echo $(( ($(date +%s) - $(stat -c %Y "$n")) / 86400 )); else echo -1; fi; }

layers() {  # "key ok|bad" for every layer
  local id
  fw_host && echo "fw_host ok" || echo "fw_host bad"
  for id in $CTS; do fw_ct "$id" && echo "fw_ct$id ok" || echo "fw_ct$id bad"; done
  ssh_keys && echo "ssh_keys ok" || echo "ssh_keys bad"
  f2b_up && echo "fail2ban ok" || echo "fail2ban bad"
  panel_acl && echo "panel_acl ok" || echo "panel_acl bad"
  if [ -x /usr/local/sbin/home-blocklist.sh ]; then blocklist_ok && echo "blocklist ok" || echo "blocklist bad"; fi
}
layer_name() {
  case "$1" in
    fw_host) L "сетевой экран сервера" "host firewall" ;;
    fw_ct*) L "сетевой экран контейнера ${1#fw_ct}" "firewall of container ${1#fw_ct}" ;;
    ssh_keys) L "вход по SSH только по ключу" "SSH logins by key only" ;;
    fail2ban) L "блокировка перебора паролей (fail2ban)" "brute-force blocking (fail2ban)" ;;
    blocklist) L "чёрный список сканеров и атакующих (обновляется каждые 6 ч)" "blocklist of known scanners and attackers (refreshed every 6 h)" ;;
    panel_acl) L "панель Proxmox отвечает только дому и Tailscale" "Proxmox panel answers only to home and Tailscale" ;;
  esac
}

write_metrics() {  # write_metrics ok total
  local tmp="$PROM.$$" r=0
  [ -d "$(dirname "$PROM")" ] || return 0
  reboot_needed && r=1
  {
    echo "# HELP home_security_layers_ok Protection layers that are in place"
    echo "# TYPE home_security_layers_ok gauge"
    echo "home_security_layers_ok $1"
    echo "# TYPE home_security_layers_total gauge"
    echo "home_security_layers_total $2"
    echo "# HELP home_security_banned Addresses banned by fail2ban right now"
    echo "# TYPE home_security_banned gauge"
    echo "home_security_banned $(f2b_count 'Currently banned')"
    echo "# TYPE home_security_unexpected_ports gauge"
    echo "home_security_unexpected_ports $(unexpected_ports | wc -w)"
    echo "# HELP home_security_reboot_needed 1 when a newer kernel is installed than the one running"
    echo "# TYPE home_security_reboot_needed gauge"
    echo "home_security_reboot_needed $r"
    echo "# TYPE home_backup_age_days gauge"
    echo "home_backup_age_days $(backup_age)"
  } > "$tmp" && chmod 644 "$tmp" && mv "$tmp" "$PROM"
}

check_mode() {
  local all ok total bad p
  all=$(layers); total=$(echo "$all" | wc -l); ok=$(echo "$all" | grep -c ' ok$')
  write_metrics "$ok" "$total"
  echo "$all" | awk '$2 == "bad" {print $1}' | while read -r bad; do layer_name "$bad"; echo; done
  p=$(unexpected_ports)
  [ -n "$p" ] && echo "$(L "неожиданно открытые порты" "unexpected open ports"): $p"
  return 0
}

summary_mode() {
  local all ok total
  all=$(layers); total=$(echo "$all" | wc -l); ok=$(echo "$all" | grep -c ' ok$')
  if [ "$ok" = "$total" ]; then printf '🛡 %s' "$(L "Защита: все $total слоёв на месте" "Protection: all $total layers in place")"
  else printf '⚠️ %s' "$(L "Защита ослаблена: $ok из $total слоёв (подробно: /security)" "Protection weakened: $ok of $total layers (details: /security)")"; fi
  echo " · $(L "блокировок с запуска" "bans since start"): $(f2b_count 'Total banned')"
  reboot_needed && echo "♻️ $(L "Стоит перезагрузить сервер: установлено новое ядро" "A reboot is due: a newer kernel is installed") ($(newest_kernel))"
  return 0
}

text_mode() {
  local all ok total key st banned list p up age
  all=$(layers); total=$(echo "$all" | wc -l); ok=$(echo "$all" | grep -c ' ok$')
  if [ "$ok" = "$total" ]; then echo "🛡 $(L "Защита сервера: все $total слоёв на месте" "Server protection: all $total layers in place")"
  else echo "⚠️ $(L "Защита ослаблена: работает $ok из $total слоёв" "Protection weakened: $ok of $total layers work")"; fi
  while read -r key st; do
    [ "$st" = ok ] && printf '  ✓ ' || printf '  ✗ '
    layer_name "$key"; echo
  done <<<"$all"

  banned=$(f2b_count 'Currently banned')
  echo "🚫 $(L "Заблокировано сейчас" "Banned right now"): $banned · $(L "всего с запуска" "since start"): $(f2b_count 'Total banned')"
  if [ "$banned" -gt 0 ]; then
    list=$(f2b_list)
    echo "  $list"
    echo "  $(L "Снять блокировку: /unban адрес" "Lift a ban: /unban address")"
  fi
  echo "🔑 $(L "Неверных входов за сутки" "Failed logins in 24 h"): $(L "панель" "panel") $(journalctl -u pvedaemon --since '24 hours ago' --no-pager -q 2>/dev/null | grep -c 'authentication failure'), SSH $(journalctl -u ssh --since '24 hours ago' --no-pager -q 2>/dev/null | grep -ciE 'Failed password|Invalid user|Connection closed by authenticating user')"

  local bl tl; bl=$(/usr/local/sbin/home-blocklist.sh status 2>/dev/null)
  bv() { echo "$bl" | tr ' ' '\n' | sed -n "s/^$1=//p"; }
  if [ -n "$bl" ]; then
    tl=$(bv torrent_limit_drops); [ "$tl" = none ] && tl="" || tl=" · $(L "напор на торрент отбит" "torrent floods stopped"): $tl"
    echo "🧱 $(L "Чёрный список" "Blocklist"): $(bv entries) $(L "адресов · отброшено пакетов" "addresses · packets dropped"): $(bv dropped_packets)$tl"
  fi

  p=$(unexpected_ports)
  if [ -n "$p" ]; then echo "⚠️ $(L "Неожиданно открытые порты сервера" "Unexpected open ports on the host"): $p"
  else echo "👂 $(L "Открытые порты сервера: только ожидаемые" "Open ports on the host: only the expected ones")"; fi

  up=$(apt list --upgradable 2>/dev/null | grep -vc '^Listing')
  echo "🔄 $(L "Обновлений Proxmox" "Pending Proxmox updates"): $up · $(L "обновления безопасности Debian ставятся сами" "Debian security updates install on their own")"
  if reboot_needed; then echo "♻️ $(L "Стоит перезагрузить сервер, когда удобно: установлено новое ядро" "Reboot when convenient: a newer kernel is installed") ($(newest_kernel))"
  else echo "♻️ $(L "Перезагрузка не нужна" "No reboot needed")"; fi

  age=$(backup_age)
  [ "$age" -ge 0 ] && echo "💾 $(L "Последний бэкап" "Latest backup"): $age $(L "дн. назад" "days ago")"
  return 0
}

case "$1" in
  text) text_mode ;;
  summary) summary_mode ;;
  check) check_mode ;;
  *) echo "usage: $0 text|summary|check" >&2; exit 1 ;;
esac
