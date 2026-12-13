#!/bin/bash
# Actions behind the Telegram commands that change something (home-report.sh only reads).
#   home-control.sh charge [percent] | fan [quiet|balanced|performance|apply] | wake | pc | parsec | pcreboot yes | unban <ip>
# Config: /etc/home-alert.conf (PC_MAC, PC_IP, PC_SSH_USER), /etc/default/battery-limit, /etc/default/home-thermal
# /wake needs the PC on a cable: a PC on Wi-Fi can't be woken from off.
. /usr/local/sbin/home-report.sh   # L, tmax and the config; does nothing when sourced
LIMIT_CONF=/etc/default/battery-limit
THERMAL_CONF=/etc/default/home-thermal
TURBO=/sys/devices/system/cpu/intel_pstate/no_turbo

charge() {  # charge [percent]: show or set the charge limit (recharge starts 5 points below it)
  if [ -n "$1" ]; then
    if [[ $1 =~ ^[0-9]{2,3}$ ]] && [ "$1" -ge 50 ] && [ "$1" -le 100 ]; then
      printf 'CHARGE_MAX=%s\nCHARGE_MIN=%s\n' "$1" "$(( $1 - 5 ))" > "$LIMIT_CONF"
      CHARGE_MAX=$1; CHARGE_MIN=$(( $1 - 5 ))
      /usr/local/sbin/battery-limit.sh   # apply right away
    else
      L "Укажи число от 50 до 100, например /charge 80" "Give a number from 50 to 100, e.g. /charge 80"; echo; return
    fi
  fi
  echo "🎯 $(L "Лимит зарядки" "Charge limit"): ${CHARGE_MAX}% ($(L "подзарядка с" "recharge from") ${CHARGE_MIN}%)"
  battery_text | head -1
  echo "$(L "Изменить" "Change"): /charge 80"
}

VPC=/sys/bus/platform/devices/VPC2004:00
fan_apply() {  # fan_apply quiet|balanced|performance: CPU governor, energy preference, turbo, Lenovo's thermal mode and fan
  # On Lenovo IdeaPads the laptop's own modes work too: ideapad_laptop with allow_v4_dytc=Y (/etc/modprobe.d/ideapad-dytc.conf)
  # gives platform_profile (Lenovo's low-power/balanced/performance), and fan_mode takes 0 super silent, 1 standard,
  # 4 the strongest cooling. Measured: 4 threads reached 95 °C after 36 s with performance+4, after 14 s without.
  # The fan itself follows the temperature (home-fan.service): standard, the strongest from 75 °C; quiet keeps it silent.
  local gov epp nt c pp fm
  case "$1" in
    quiet) gov=powersave; epp=power; nt=1; pp=low-power; fm=0 ;;
    performance) gov=performance; epp=performance; nt=0; pp=performance; fm=1 ;;   # home-fan.sh: 4 from 75 °C
    *) gov=powersave; epp=balance_performance; nt=0; pp=balanced; fm=1 ;;
  esac
  [ -w /sys/firmware/acpi/platform_profile ] && echo "$pp" > /sys/firmware/acpi/platform_profile 2>/dev/null
  [ -w "$VPC/fan_mode" ] && echo "$fm" > "$VPC/fan_mode" 2>/dev/null
  for c in /sys/devices/system/cpu/cpu[0-9]*/cpufreq; do
    echo "$gov" > "$c/scaling_governor" 2>/dev/null
    [ -w "$c/energy_performance_preference" ] && echo "$epp" > "$c/energy_performance_preference" 2>/dev/null
  done
  [ -w "$TURBO" ] && echo "$nt" > "$TURBO"
}
fan() {  # fan [profile]: show or set the cooling profile
  local cur=balanced nt
  PROFILE=balanced; [ -r "$THERMAL_CONF" ] && . "$THERMAL_CONF"; cur=$PROFILE
  case "$1" in
    quiet|balanced|performance) fan_apply "$1"; printf 'PROFILE=%s\n' "$1" > "$THERMAL_CONF"; cur=$1 ;;
    apply) fan_apply "$cur"; return ;;
    "") ;;
    *) L "Профили: quiet, balanced, performance" "Profiles: quiet, balanced, performance"; echo; return ;;
  esac
  nt=$(cat $TURBO 2>/dev/null)
  echo "🌀 $(L Профиль Profile): $cur ($(L процессор CPU): $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor), $(L турбо turbo) $([ "$nt" = 0 ] && L вкл on || L выкл off), Lenovo: $(cat /sys/firmware/acpi/platform_profile 2>/dev/null || echo -))"
  echo "🌡 $(L Процессор CPU): $(tmax)°C"
  [ -r /run/home-fan ] && echo "🌀 $(L "Вентилятор" "Fan"): $( [ "$(cat /run/home-fan)" = max ] && L "максимум (процессор горячий)" "maximum (CPU hot)" || L "обычный, максимум включится с 75°C" "standard, maximum from 75°C")"
  echo "/fan quiet — $(L "тихо: турбо выключен, вентилятор тихий" "quiet: turbo off, silent fan")"
  echo "/fan balanced — $(L "по умолчанию" "default")"
  echo "/fan performance — $(L "максимум: турбо, режим Lenovo «производительность»" "maximum: turbo, Lenovo performance mode")"
  echo "ℹ️ $(L "Вентилятор сам уходит на максимум с 75°C (предел процессора 100°C) и возвращается ниже 68°C." "The fan goes to maximum from 75°C (the CPU's limit is 100°C) and back under 68°C.")"
}

pc_state() {  # awake: answers ping | present: answers ARP only (asleep, or ping blocked) | absent: not on the network
  ip neigh flush to "$PC_IP" >/dev/null 2>&1
  if ping -c1 -W2 "$PC_IP" >/dev/null 2>&1; then echo awake; return; fi
  case "$(ip neigh show "$PC_IP" 2>/dev/null | awk '{print $NF}')" in
    FAILED|INCOMPLETE|"") echo absent ;;
    *) echo present ;;
  esac
}
pc_text() {
  case "$1" in
    awake) echo "🟢 $(L "ПК включён и отвечает на ping" "The PC is on and answers ping")" ;;
    present) echo "🟡 $(L "ПК в сети, но на ping не отвечает: спит (режим ожидания) или Windows блокирует ping" "The PC is on the network but does not answer ping: asleep (standby) or Windows blocks ping")" ;;
    *) echo "🔴 $(L "ПК не в сети: выключен, в гибернации или без Wi-Fi" "The PC is not on the network: off, hibernating or without Wi-Fi")" ;;
  esac
}
PC_SSH_USER=${PC_SSH_USER:-pc}
pc_ssh() {  # pc_ssh status|parsec-restart|reboot: run an allowed command on the PC (restricted SSH key, see pc-remote/)
  timeout 25 ssh -i /root/.ssh/pc_bot_ed25519 -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new \
    "$PC_SSH_USER@$PC_IP" "$1" 2>/dev/null </dev/null | tr -d '\r'
}
pc_parsec() {  # /parsec: restart the Parsec service on the PC
  if [ -z "$PC_IP" ]; then L "Не задан PC_IP в /etc/home-alert.conf" "PC_IP is not set in /etc/home-alert.conf"; echo; return; fi
  local out; out=$(pc_ssh parsec-restart)
  if [ -n "$out" ]; then echo "🔄 $(L "Parsec на ПК перезапущен" "Parsec restarted on the PC"): $out"
  else echo "🔴 $(L "ПК не ответил по SSH (выключен, спит или нет сети). Проверь /pc" "The PC did not answer over SSH (off, asleep or offline). Check /pc")"; fi
}
pc_reboot() {  # /pcreboot yes: reboot the PC (asks for confirmation first)
  if [ -z "$PC_IP" ]; then L "Не задан PC_IP в /etc/home-alert.conf" "PC_IP is not set in /etc/home-alert.conf"; echo; return; fi
  if [ "$1" != yes ]; then echo "⚠️ $(L "Это перезагрузит ПК, несохранённое пропадёт. Подтверди: /pcreboot yes" "This reboots the PC, unsaved work is lost. Confirm: /pcreboot yes")"; return; fi
  local out; out=$(pc_ssh reboot)
  if [ -n "$out" ]; then echo "🔁 $(L "ПК перезагружается" "The PC is rebooting"): $out. $(L "Parsec будет доступен через 1-2 минуты" "Parsec will be available in 1-2 minutes")"
  else echo "🔴 $(L "ПК не ответил по SSH" "The PC did not answer over SSH")"; fi
}
pc() {  # /pc: is the PC off, asleep or on
  if [ -z "$PC_IP" ]; then L "Не задан PC_IP в /etc/home-alert.conf" "PC_IP is not set in /etc/home-alert.conf"; echo; return; fi
  local st since svc; st=$(pc_ssh status)
  if [ -n "$st" ]; then
    since=$(sed -n 's/.*up since \([0-9/]* [0-9:]*\).*/\1/p' <<<"$st"); svc=$(sed -n 's/.*Parsec service: \([A-Za-z]*\).*/\1/p' <<<"$st")
    since=$([ -n "$since" ] && date -d "$since" '+%d.%m %H:%M' 2>/dev/null)
    if [ -n "$since" ]; then
      echo "🟢 $(L "ПК включён с" "The PC has been on since") $since"
      if [ "$svc" = Running ]; then echo "🎮 $(L "Parsec работает" "Parsec is running")"; else echo "⚠️ $(L "Parsec не работает ($svc). Перезапустить: /parsec" "Parsec is not running ($svc). Restart: /parsec")"; fi
    else echo "🟢 $(L "ПК включён" "The PC is on") ($st)"; fi
    return
  fi
  pc_text "$(pc_state)"
}

wake() {  # send a Wake-on-LAN magic packet to PC_MAC, then watch PC_IP for 30 s
  local before now
  if [ -z "$PC_MAC" ]; then L "Не задан PC_MAC в /etc/home-alert.conf" "PC_MAC is not set in /etc/home-alert.conf"; echo; return; fi
  if [ -n "$PC_IP" ]; then
    before=$(pc_state)
    if [ "$before" = awake ]; then pc_text awake; return; fi
    [ "$before" = absent ] && echo "$(pc_text absent)"
  fi
  python3 - "$PC_MAC" "$PC_IP" <<'PY' || { L "Неверный PC_MAC" "Invalid PC_MAC"; echo; return; }
import socket, sys, time
mac = bytes.fromhex(sys.argv[1].replace(":", "").replace("-", ""))
assert len(mac) == 6
packet = b"\xff" * 6 + mac * 16
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
ip = sys.argv[2]
targets = [("255.255.255.255", 9)]
if ip:
    targets += [(ip.rsplit(".", 1)[0] + ".255", 9), (ip.rsplit(".", 1)[0] + ".255", 7), (ip, 9)]
for _ in range(3):
    for target in targets:
        sock.sendto(packet, target)
    time.sleep(1)
PY
  echo "📡 $(L "Сигнал включения отправлен на" "Magic packet sent to") $PC_MAC"
  [ -n "$PC_IP" ] || return
  for _ in $(seq 6); do
    sleep 4
    now=$(pc_state)
    if [ "$now" = awake ]; then echo "✅ $(L "ПК проснулся и отвечает" "The PC woke up and answers")"; return; fi
    if [ "$before" = absent ] && [ "$now" = present ]; then echo "✅ $(L "ПК появился в сети (ping Windows блокирует)" "The PC appeared on the network (Windows blocks ping)")"; return; fi
  done
  pc_text "$now"
  [ "$now" = present ] && echo "$(L "Не понять, проснулся ли он: разреши в Windows ping из локальной сети (см. памятку)" "Cannot tell whether it woke up: allow ping from the local network in Windows (see the notes)")"
}

unban() {  # unban <ip>: lift a fail2ban ban (for when the owner mistyped the password)
  local ip=$1 n
  [[ $ip =~ ^[0-9a-fA-F:.]+$ ]] || { echo "$(L "Напишите так: /unban 192.168.1.50" "Usage: /unban 192.168.1.50")"; return; }
  n=$(fail2ban-client unban "$ip" 2>/dev/null)
  if [ "${n:-0}" -ge 1 ] 2>/dev/null; then echo "✅ $(L "Блокировка с адреса $ip снята" "The ban on $ip is lifted")"
  else echo "ℹ️ $(L "Адрес $ip не был заблокирован" "$ip was not banned")"; fi
}

[[ ${BASH_SOURCE[0]} != "$0" ]] && return 0
case "$1" in
  unban) unban "$2" ;;
  charge) charge "$2" ;;
  fan) fan "$2" ;;
  wake) wake ;;
  pc) pc ;;
  parsec) pc_parsec ;;
  pcreboot) pc_reboot "$2" ;;
  *) echo "usage: $0 charge [percent] | fan [quiet|balanced|performance|apply] | wake | pc | parsec | pcreboot yes | unban <ip>" >&2; exit 1 ;;
esac
