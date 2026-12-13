#!/bin/bash
# Text reports for Telegram. Used by home-bot.sh (commands) and home-digest.sh (daily / weekly digest).
#   home-report.sh status|battery|system|services|ads|check <domain>|backup|daily|weekly|help
# Config: /etc/home-alert.conf. HOME_LANG=ru|en picks the language of the texts.
. /etc/home-alert.conf || exit 1
: "${ADGUARD_CT:=111}" "${ADGUARD_IP:=192.168.1.11}" "${ADGUARD_URL:=http://$ADGUARD_IP}"
: "${MONITOR_CT:=112}" "${MONITOR_IP:=192.168.1.12}" "${ROUTER_IP:=192.168.1.1}"
STATE=/var/lib/home-watchdog
BAT=/sys/class/power_supply/BAT0
MAINS=/sys/class/power_supply/ADP0/online
CONSERVATION=/sys/bus/platform/drivers/ideapad_acpi/VPC2004:00/conservation_mode
CHARGE_MAX=80; CHARGE_MIN=75; [ -r /etc/default/battery-limit ] && . /etc/default/battery-limit

L() { if [ "$HOME_LANG" = ru ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }  # L "русский" "english"
USB_MNT=${USB_MNT:-}   # optional second copy of the backups (a USB drive mounted there, with a dump/ folder)
ALL_CTS="$ADGUARD_CT $MONITOR_CT $EXTRA_CTS"   # EXTRA_CTS: your other containers (see home-alert.conf)
ctname() {  # the container's host name from Proxmox
  case "$1" in
    "$ADGUARD_CT") printf AdGuard ;; "$MONITOR_CT") L "Мониторинг" "Monitoring" ;;
    *) pct config "$1" 2>/dev/null | sed -n 's/^hostname: //p' | grep . || printf CT ;;
  esac
}
yes_no() { "$@" >/dev/null 2>&1 && printf '✓' || printf '✗'; }

ag() {  # ag /control/... -> JSON from the AdGuard API (fails when no service user is configured)
  [ -n "$ADGUARD_USER" ] || return 1
  curl -fsS -m 8 -K - "${ADGUARD_URL}$1" 2>/dev/null <<<"user = \"${ADGUARD_USER}:${ADGUARD_PASS}\""
}
pc_of() { awk -v b="${1:-0}" -v q="${2:-0}" 'BEGIN { if (q > 0) printf "%.0f", b * 100 / q; else printf "0" }'; }

uptime_h() {
  local s d h m; s=$(cut -d. -f1 /proc/uptime); d=$((s / 86400)); h=$((s % 86400 / 3600)); m=$((s % 3600 / 60))
  if [ "$d" -gt 0 ]; then printf '%s %s %s %s' "$d" "$(L д d)" "$h" "$(L ч h)"
  elif [ "$h" -gt 0 ]; then printf '%s %s %s %s' "$h" "$(L ч h)" "$m" "$(L мин min)"
  else printf '%s %s' "$m" "$(L мин min)"; fi
}
tmax() { local m=0 v z; for z in /sys/class/thermal/thermal_zone*/temp; do v=$(( $(cat "$z" 2>/dev/null || echo 0) / 1000 )); [ "$v" -gt "$m" ] && m=$v; done; echo "$m"; }
disk_used() { df --output=pcent "$1" | tail -1 | tr -dc 0-9; }
lvm_used() { lvs --noheadings -o data_percent pve/data 2>/dev/null | tr -d ' ' | cut -d. -f1; }
ct_disk() { pct exec "$MONITOR_CT" -- df --output=pcent / 2>/dev/null | tail -1 | tr -dc 0-9; }
ct_up() { pct status "$1" 2>/dev/null | grep -q running; }
http_code() { curl -s -m 8 -o /dev/null -w '%{http_code}' -H "Host: $1" "http://${MONITOR_IP}$2"; }

# --- what the watchdog currently holds as a problem
label() {
  case "$1" in
    battery) L "низкий заряд на батарее" "low battery" ;;
    mains) L "нет сетевого питания" "no mains power" ;;
    disk_root) L "диск сервера заполнен" "root disk full" ;;
    disk_lvm) L "хранилище контейнеров заполнено" "container storage full" ;;
    disk_monitor) L "диск контейнера мониторинга заполнен" "monitor container disk full" ;;
    disk_ct*) L "диск контейнера ${1#disk_ct} ($(ctname "${1#disk_ct}")) заполнен" "disk of container ${1#disk_ct} ($(ctname "${1#disk_ct}")) full" ;;
    backup_ct*) L "бэкап контейнера ${1#backup_ct} устарел" "backup of container ${1#backup_ct} is stale" ;;
    temp) L "перегрев процессора" "CPU overheating" ;;
    mem) L "мало памяти" "low memory" ;;
    ct*) L "контейнер ${1#ct} ($(ctname "${1#ct}")) не запущен" "container ${1#ct} ($(ctname "${1#ct}")) is down" ;;
    usb) L "копия бэкапов на USB-диске" "backup copy on the USB drive" ;;
    docker) L "сервисы Docker" "Docker services" ;;
    kuma) L "Uptime Kuma не отвечает" "Uptime Kuma is down" ;;
    grafana) L "Grafana не отвечает" "Grafana is down" ;;
    prom) L "Prometheus не собирает метрики" "Prometheus is not scraping" ;;
    dns) L "AdGuard не отвечает на DNS" "AdGuard is not answering DNS" ;;
    tailscale) L "Tailscale не работает" "Tailscale is down" ;;
    backup) L "бэкапы устарели" "backups are stale" ;;
    bot) L "Telegram-бот" "Telegram bot" ;;
    security) L "защита ослаблена (подробно: /security)" "protection weakened (details: /security)" ;;
    *) printf '%s' "$1" ;;
  esac
}
problems() {
  local f
  for f in "$STATE"/*; do
    [ -f "$f" ] && [ "$(cut -d' ' -f1 "$f" 2>/dev/null)" = bad ] && { label "$(basename "$f")"; echo; }
  done
}
verdict() {
  local p; p=$(problems | paste -sd, - | sed 's/,/, /g')
  if [ -n "$p" ]; then echo "⚠️ $(L Проблемы Problems): $p"; else echo "✅ $(L "Всё в порядке" "All good")"; fi
}

# --- power
time_left() {  # " (~1 h 20 min)" while discharging, nothing otherwise
  local st pw now; st=$(cat $BAT/status 2>/dev/null); pw=$(cat $BAT/power_now 2>/dev/null); now=$(cat $BAT/energy_now 2>/dev/null)
  if [ "$st" = Discharging ] && [ "${pw:-0}" -gt 0 ]; then
    awk -v n="$now" -v p="$pw" -v h="$(L ч h)" -v m="$(L мин min)" 'BEGIN { x = int(n / p * 60); printf " (~%d %s %02d %s)", x / 60, h, x % 60, m }'
  fi
}
power_short() {
  local cap ac; cap=$(cat $BAT/capacity 2>/dev/null); ac=$(cat $MAINS 2>/dev/null)
  if [ "$ac" = 1 ]; then echo "🔌 $(L "Питание: сеть, заряд" "Power: mains, charge") ${cap}%"
  else echo "🪫 $(L "НА БАТАРЕЕ, заряд" "ON BATTERY, charge") ${cap}%$(time_left)"; fi
}
battery_text() {
  [ -d "$BAT" ] || { L "Батарея не найдена" "No battery found"; echo; return; }
  local cap st ac full design pw cyc stw
  cap=$(cat $BAT/capacity); st=$(cat $BAT/status); ac=$(cat $MAINS 2>/dev/null)
  full=$(cat $BAT/energy_full); design=$(cat $BAT/energy_full_design); pw=$(cat $BAT/power_now); cyc=$(cat $BAT/cycle_count)
  case "$st" in
    Charging) stw=$(L "заряжается" "charging") ;;
    Discharging) stw=$(L "разряжается" "discharging") ;;
    Full) stw=$(L "полная" "full") ;;
    *) if [ "$(cat $CONSERVATION 2>/dev/null)" = 1 ] && [ "$cap" -ge "$CHARGE_MIN" ]; then stw=$(L "держит лимит" "holding the limit")
       else stw=$(L "не заряжается" "not charging"); fi ;;
  esac
  echo "🔋 $(L Заряд Charge): ${cap}% ($stw)$(time_left)"
  echo "🔌 $(L Зарядка Charger): $([ "$ac" = 1 ] && L "подключена" "connected" || L "ОТКЛЮЧЕНА" "NOT connected")"
  awk -v p="$pw" -v l="$(L "Расход батареи" "Battery power")" -v w="$(L "Вт" "W")" 'BEGIN { if (p > 500000) printf "⚡ %s: %.1f %s\n", l, p / 1000000, w }'
  awk -v f="$full" -v d="$design" -v l="$(L "Здоровье батареи" "Battery health")" -v t="$(L "от начальной ёмкости" "of original capacity")" 'BEGIN { printf "❤️ %s: %.0f%% %s\n", l, f / d * 100, t }'
  echo "🔁 $(L "Циклов зарядки" "Charge cycles"): $cyc"
  echo "🎯 $(L "Лимит зарядки" "Charge limit"): ${CHARGE_MAX}% ($(L "подзарядка с" "recharge from") ${CHARGE_MIN}%)"
  echo "⏻ $(L "Автовыключение на батарее при" "Auto-shutdown on battery at") 10%: $(systemctl is-active -q battery-guard.timer && L "включено" "on" || L "ВЫКЛЮЧЕНО" "OFF")"
}

# --- system and services
fan_note() {  # " · fan standard" (written by home-fan.service, Lenovo laptops)
  [ -r /run/home-fan ] || return 0
  if [ "$(cat /run/home-fan)" = max ]; then echo " · $(L "вентилятор на максимуме" "fan at maximum")"; else echo " · $(L "вентилятор обычный" "fan standard")"; fi
}
speed_line() {  # the last internet speed test (Speedtest Tracker in the monitor container); week: also the slowest of 7 days
  local last low
  last=$(pct exec "$MONITOR_CT" -- sqlite3 /opt/stack/speedtest/database.sqlite "select round(download*8/1e6)||'|'||round(upload*8/1e6)||'|'||round(ping)||'|'||strftime('%d.%m %H:%M',created_at,'localtime') from results where status='completed' order by id desc limit 1" 2>/dev/null)
  [ -n "$last" ] || return 0
  IFS='|' read -r d u p t <<< "$last"
  echo "🌐 $(L Интернет Internet): ${d%.0} ↓ / ${u%.0} ↑ $(L Мбит/с Mbit/s), $(L пинг ping) ${p%.0} $(L мс ms) ($(L замер test) $t)"
  if [ "$1" = week ]; then
    low=$(pct exec "$MONITOR_CT" -- sqlite3 /opt/stack/speedtest/database.sqlite "select round(min(download)*8/1e6) from results where status='completed' and created_at > datetime('now','-7 days')" 2>/dev/null)
    [ -n "$low" ] && echo "   $(L "самый медленный замер за неделю" "slowest test this week"): ${low%.0} ↓"
  fi
}
system_text() {
  local mt ma
  mt=$(awk '/MemTotal/ {printf "%.1f", $2 / 1048576}' /proc/meminfo); ma=$(awk '/MemAvailable/ {printf "%.1f", $2 / 1048576}' /proc/meminfo)
  echo "⏱ $(L Работает Uptime): $(uptime_h)"
  echo "⚙️ $(L Нагрузка Load): $(cut -d' ' -f1-3 /proc/loadavg)"
  echo "🌡 $(L Процессор CPU): $(tmax)°C$(fan_note)"
  echo "🧠 $(L Память Memory): $(L "свободно ${ma} из ${mt} ГБ" "${ma} of ${mt} GB free")"
  echo "💽 $(L "Занято на дисках" "Disk use"): $(L система system) $(disk_used /)% · $(L контейнеры containers) $(lvm_used)% · $(L мониторинг monitor) $(ct_disk)%"
}
services_text() {
  local run n unh all kc gc ts id line=""
  for id in $ALL_CTS; do line="$line$([ -n "$line" ] && echo ' · ')$(ctname "$id") $(yes_no ct_up "$id")"; done
  echo "🧩 $(L Контейнеры Containers): $line"
  run=$(pct exec "$MONITOR_CT" -- docker ps --format '{{.Names}} {{.Status}}' 2>/dev/null)
  n=$(grep -c . <<<"$run"); unh=$(grep -c unhealthy <<<"$run")
  all=$(pct exec "$MONITOR_CT" -- docker ps -aq 2>/dev/null | grep -c .)
  echo "🐳 Docker: $(L "работает $n из $all, с ошибками $unh" "$n of $all running, $unh unhealthy")"
  kc=$(http_code status.home /); gc=$(http_code grafana.home /api/health)
  echo "📈 Uptime Kuma $([[ $kc =~ ^(200|302)$ ]] && echo ✓ || echo ✗) · Grafana $([ "$gc" = 200 ] && echo ✓ || echo ✗)"
  ts=$(tailscale status --json 2>/dev/null | jq -r .BackendState 2>/dev/null)
  echo "🌐 $(L Интернет Internet) $(yes_no ping -c1 -W2 1.1.1.1) · $(L Роутер Router) $(yes_no ping -c1 -W2 "$ROUTER_IP") · DNS $(yes_no timeout 5 nslookup example.com "$ADGUARD_IP") · Tailscale $([ "$ts" = Running ] && echo ✓ || echo ✗)"
}

# --- ad blocking (AdGuard API)
ads_stats() {  # today_q today_b yesterday_q yesterday_b week_q week_b days_kept
  jq -r '. as $s | ($s.time_units == "days") as $d
    | [ (if $d then ($s.dns_queries | last) else ($s.dns_queries | add) end),
        (if $d then ($s.blocked_filtering | last) else ($s.blocked_filtering | add) end),
        (if $d then ($s.dns_queries[-2] // 0) else ($s.dns_queries | add) end),
        (if $d then ($s.blocked_filtering[-2] // 0) else ($s.blocked_filtering | add) end),
        ($s.dns_queries[-7:] | add), ($s.blocked_filtering[-7:] | add), ($s.dns_queries | length) ] | @tsv' <<<"$1"
}
ads_line() {  # ads_line today|yesterday|week
  local S tq tb yq yb wq wb nd q b lbl
  S=$(ag /control/stats) && [ -n "$S" ] || { echo "🛡 $(L "Реклама: нет данных от AdGuard" "Ads: no data from AdGuard")"; return; }
  read -r tq tb yq yb wq wb nd <<<"$(ads_stats "$S")"
  case "$1" in
    yesterday) q=$yq; b=$yb; lbl=$(L "Реклама вчера" "Ads yesterday") ;;
    week) q=$wq; b=$wb; lbl=$(L "Реклама за 7 дней" "Ads, 7 days") ;;
    *) q=$tq; b=$tb; lbl=$(L "Реклама сегодня" "Ads today") ;;
  esac
  if [ "${q:-0}" -gt 0 ]; then echo "🛡 $lbl: $(L "заблокировано $b из $q запросов" "blocked $b of $q queries") ($(pc_of "$b" "$q")%)"
  else echo "🛡 $lbl: $(L "нет данных" "no data")"; fi
}
top_blocked() { ag /control/stats | jq -r '.top_blocked_domains[:5][] | to_entries[0] | "  \(.key) — \(.value)"'; }
ads_text() {
  local st F
  ag /control/stats >/dev/null || { ads_line today; return; }
  st=$(ag /control/status | jq -r 'if .protection_enabled then "on" else "off" end')
  echo "🛡 AdGuard: $([ "$st" = on ] && L "защита включена" "protection on" || L "ЗАЩИТА ВЫКЛЮЧЕНА" "protection OFF")"
  ads_line today; ads_line yesterday; ads_line week
  F=$(ag /control/filtering/status | jq -r '[(.filters // [])[] | select(.enabled)] | "\(length) \(map(.rules_count) | add)"')
  echo "📚 $(L "Подключено списков" "Lists enabled"): ${F% *}, $(L "правил" "rules"): ${F#* }"
  echo "🔝 $(L "Чаще всего блокируется" "Most blocked"):"; top_blocked
}
check_text() {
  local d=${1,,} r reason rule fid fname ans why
  d=${d#*://}; d=${d%%/*}
  [[ $d =~ ^[a-z0-9]([a-z0-9._-]{0,251}[a-z0-9])?$ ]] || { L "Пример: /check doubleclick.net" "Example: /check doubleclick.net"; echo; return; }
  r=$(ag "/control/filtering/check_host?name=$d") || { L "AdGuard API недоступен" "AdGuard API unavailable"; echo; return; }
  reason=$(jq -r .reason <<<"$r"); rule=$(jq -r '.rule // ""' <<<"$r"); fid=$(jq -r '.filter_id // 0' <<<"$r")
  fname=$(ag /control/filtering/status | jq -r --argjson id "${fid:-0}" '(.filters // [])[] | select(.id == $id) | .name' 2>/dev/null)
  ans=$(dig +short +time=3 +tries=1 @"$ADGUARD_IP" "$d" A 2>/dev/null | head -3 | paste -sd' ')
  case "$reason" in
    NotFilteredNotFound) echo "✅ $d — $(L "не заблокирован" "not blocked")" ;;
    NotFilteredWhiteList) echo "✅ $d — $(L "разрешён правилом" "allowed by a rule")" ;;
    Filtered*)
      case "$reason" in
        FilteredBlackList) why=$(L "есть в списке блокировки" "on a blocklist") ;;
        FilteredSafeBrowsing) why=$(L "опасный сайт" "dangerous site") ;;
        FilteredParental) why=$(L "сайт для взрослых" "adult site") ;;
        FilteredBlockedService) why=$(L "сервис выключен в AdGuard" "service blocked in AdGuard") ;;
        *) why=$reason ;;
      esac
      echo "🚫 $d — $(L "ЗАБЛОКИРОВАН" "BLOCKED"): $why" ;;
    *) echo "ℹ️ $d — $reason" ;;
  esac
  [ -n "$rule" ] && echo "$(L Правило Rule): $rule"
  [ -n "$fname" ] && echo "$(L Список List): $fname"
  echo "$(L "Ответ AdGuard" "AdGuard answer"): ${ans:-—}"
}

# --- backups: the newest dump of each container on the server and on the optional USB drive
newest_dump() { ls -t "$1"/vzdump-lxc-"$2"-*.zst 2>/dev/null | head -1; }   # newest_dump <folder> <container id>
days_old() { echo $(( ($(date +%s) - $(stat -c %Y "$1")) / 86400 )); }
dump_date() { date -d @"$(stat -c %Y "$1")" '+%d.%m'; }
backup_text() {
  local id f u line none; none=$(L "нет" "none")
  echo "💾 $(L "Бэкапы (по расписанию: воскресенье 03:30)" "Backups (scheduled: Sunday 03:30)")"
  [ -n "$USB_MNT" ] && ! mountpoint -q "$USB_MNT" && echo "⚠️ $(L "USB-диск для копий не подключён" "The backup USB drive is not mounted")"
  for id in $(pct list 2>/dev/null | awk 'NR>1 {print $1}'); do
    f=$(newest_dump /var/lib/vz/dump "$id")
    line="• $(ctname "$id") ($id): $(L сервер server) "
    if [ -n "$f" ]; then line="$line$(dump_date "$f"), $(du -h "$f" | cut -f1)"; else line="$line$none"; fi
    if [ -n "$USB_MNT" ]; then
      u=$(newest_dump "$USB_MNT/dump" "$id"); line="$line · USB "
      if [ -n "$u" ]; then line="$line$(dump_date "$u")"; else line="$line$none"; fi
    fi
    echo "$line"
  done
}
backup_short() {
  local new usb text
  new=$(ls -t /var/lib/vz/dump/*.zst 2>/dev/null | head -1)
  if [ -n "$new" ]; then text="💾 $(L "Бэкап" "Backup"): $(days_old "$new") $(L "дн. назад" "days ago")"
  else text="💾 $(L "Бэкап: пока нет" "Backup: none yet")"; fi
  if [ -z "$USB_MNT" ]; then :
  elif ! mountpoint -q "$USB_MNT"; then text="$text · ⚠️ $(L "USB-диск не подключён" "USB drive not mounted")"
  else
    usb=$(ls -t "$USB_MNT"/dump/*.zst 2>/dev/null | head -1)
    [ -n "$usb" ] && text="$text · USB $(days_old "$usb") $(L "дн." "d")"
  fi
  echo "$text"
}

# --- composed reports
help_text() {
  if [ "$HOME_LANG" = ru ]; then cat <<'EOF'
🤖 Что я умею

📊 Состояние сервера
/status — всё главное одним сообщением
/system — нагрузка, память, диски, температура
/services — контейнеры, сервисы, сеть
/battery — батарея
/backup — бэкапы на сервере (и на USB-диске)
/report — недельный отчёт прямо сейчас

🛡 Защита и реклама
/security — сетевой экран, блокировки, обновления
/unban адрес — снять блокировку, если сами ошиблись паролем
/ads — сколько рекламы заблокировано
/check сайт — заблокирован ли сайт и каким списком

⚙️ Настройки сервера
/charge 80 — лимит зарядки батареи
/fan — режим процессора и вентилятора: quiet, balanced, performance
/updates — проверить обновления, /updates yes — поставить совместимые

💻 Мой ПК
/pc — включён он или спит
/wake — включить ПК по сети (Wake-on-LAN, нужен кабель)
/parsec — перезапустить Parsec (по SSH, см. pc-remote/)
/pcreboot yes — перезагрузить ПК

Сам пишу сразу при проблеме, коротко каждый день в 09:00 и подробно по воскресеньям.
EOF
  else cat <<'EOF'
🤖 What I can do

📊 Server
/status — the main things in one message
/system — load, memory, disks, temperature
/services — containers, services, network
/battery — battery
/backup — backups on the server (and the USB drive)
/report — the weekly report now

🛡 Protection and ads
/security — firewall, bans, updates
/unban address — lift a ban if you mistyped the password yourself
/ads — how much advertising was blocked
/check site — is a site blocked, and by which list

⚙️ Server settings
/charge 80 — battery charge limit
/fan — CPU mode: quiet, balanced, performance
/updates — check for updates, /updates yes installs the compatible ones

💻 My PC
/pc — on or asleep
/wake — wake the PC over the network (Wake-on-LAN, needs a cable)
/parsec — restart Parsec (over SSH, see pc-remote/)
/pcreboot yes — reboot the PC

I write on my own when something breaks, briefly every day at 09:00 and in full on Sundays.
EOF
  fi
}
status_text() { verdict; power_short; system_text; services_text; ads_line today; backup_short; }
daily_text() {
  echo "☀️ $(L "Краткий отчёт" "Daily report"), $(date '+%d.%m')"
  verdict; power_short
  echo "🖥 $(L "Работает" "Up") $(uptime_h) · $(L "процессор" "CPU") $(tmax)°C$(fan_note) · $(L "диск" "disk") $(disk_used /)%"
  speed_line; ads_line yesterday; backup_short
}
weekly_text() {
  echo "📊 $(L "Недельный отчёт" "Weekly report"), $(date '+%d.%m')"
  verdict; battery_text; system_text; speed_line week; ads_line week; top_blocked; backup_text
  echo "🔄 $(L "Обновлений Proxmox" "Pending Proxmox updates"): $(apt list --upgradable 2>/dev/null | grep -vc '^Listing')"
  echo "🧷 $(L "Устройств в Tailscale" "Tailscale devices"): $(tailscale status 2>/dev/null | wc -l)"
  [ -x /usr/local/sbin/home-security.sh ] && /usr/local/sbin/home-security.sh summary
}

[[ ${BASH_SOURCE[0]} != "$0" ]] && return 0   # sourced by home-control.sh: only the functions are wanted
case "$1" in
  status) status_text ;;
  battery) battery_text ;;
  system) system_text ;;
  services) services_text ;;
  ads) ads_text ;;
  check) check_text "$2" ;;
  backup) backup_text ;;
  daily) daily_text ;;
  weekly) weekly_text ;;
  help) help_text ;;
  security) /usr/local/sbin/home-security.sh text ;;
  *) echo "usage: $0 status|battery|system|services|security|ads|check <domain>|backup|daily|weekly|help" >&2; exit 1 ;;
esac
