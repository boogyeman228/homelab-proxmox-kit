#!/bin/bash
# Home server self-heal. Run by home-selfheal.timer (90 s after boot, then every minute).
# When something is broken it fixes it and tells Telegram (at most once per 30 minutes per kind of problem).
# Checks: containers that should run, Docker and the stack in the monitor container, AdGuard answering DNS,
# tailscaled and the bot on the host, the router being reachable.
# Log: /var/log/home-selfheal.log. Config: /etc/home-alert.conf (ADGUARD_*, MONITOR_CT, ROUTER_IP, EXTRA_CTS).
exec 9>/run/home-selfheal.lock
flock -n 9 || exit 0

STATE=/var/lib/home-selfheal
LOG=/var/log/home-selfheal.log
mkdir -p "$STATE"
. /etc/home-alert.conf 2>/dev/null
: "${ADGUARD_CT:=111}" "${ADGUARD_IP:=192.168.1.11}" "${MONITOR_CT:=112}" "${ROUTER_IP:=192.168.1.1}"
NOW=$(date +%s)
UPTIME=$(cut -d. -f1 /proc/uptime)
STACK=/opt/stack/docker-compose.yml
CTS="$ADGUARD_CT $MONITOR_CT $EXTRA_CTS"   # containers that must always run

log() { echo "$(date '+%F %T') $*" >> "$LOG"; logger -t home-selfheal "$*"; }

tg() {
  [ -n "$TG_TOKEN" ] || return 0
  curl -fsS -m 15 "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TG_CHAT}" --data-urlencode "text=$1" >/dev/null 2>&1
}

# healed KEY "what was broken and what was done": always logged, Telegram at most every 30 minutes
healed() {
  local f="$STATE/notify-$1" last
  log "$2"
  last=$(cat "$f" 2>/dev/null || echo 0)
  if [ $((NOW - last)) -ge 1800 ]; then
    tg "🔧 Self-heal: $2" && echo "$NOW" > "$f"
  fi
}

# failed checks in a row: fails KEY ok|bad -> prints the count
fails() {
  local f="$STATE/fail-$1" n
  n=$(cat "$f" 2>/dev/null || echo 0)
  if [ "$2" = bad ]; then n=$((n + 1)); else n=0; fi
  echo "$n" > "$f"; echo "$n"
}

# pause between repeated fixes of the same thing (no endless restart loops)
cooldown_ok() {  # cooldown_ok KEY seconds
  local f="$STATE/heal-$1" last
  last=$(cat "$f" 2>/dev/null || echo 0)
  [ $((NOW - last)) -ge "$2" ] && echo "$NOW" > "$f"
}

ctname() { pct config "$1" 2>/dev/null | sed -n 's/^hostname: //p'; }

# ---- 1. LXC containers ----
# one pct list instead of pct status per container (each pct call starts perl and heats the CPU)
PCTLIST=$(pct list 2>/dev/null)
ct_running() { echo "$PCTLIST" | awk -v c="$1" '$1==c {print $2}' | grep -qx running; }
for ct in $CTS; do
  if ! ct_running "$ct"; then
    if cooldown_ok "ct$ct" 120; then
      pct start "$ct" >> "$LOG" 2>&1
      healed "ct$ct" "container $ct ($(ctname "$ct")) was stopped, started it again"
    fi
  fi
done

# ---- 2. Docker stack in the monitor container ----
if ct_running "$MONITOR_CT"; then
  # one check inside the container instead of three pct exec: prints NODOCKER or the services that are down
  # (a paused service counts as running: something may pause e.g. the speed test on purpose)
  chk=$(pct exec "$MONITOR_CT" -- sh -c "systemctl is-active --quiet docker || { echo NODOCKER; exit 0; }; w=\$(docker compose -f '$STACK' config --services 2>/dev/null | sort); h=\$(docker compose -f '$STACK' ps --status running --status paused --services 2>/dev/null | sort); [ -n \"\$w\" ] && echo \"\$w\" | grep -vxF \"\$h\" | tr '\n' ' '" 2>/dev/null)
  if [ "$chk" = NODOCKER ]; then
    if cooldown_ok docker 120; then
      pct exec "$MONITOR_CT" -- systemctl start docker >> "$LOG" 2>&1
      healed docker "Docker in the monitor container was not running, started it"
    fi
  elif [ -n "${chk// /}" ]; then
    if cooldown_ok stack 120; then
      pct exec "$MONITOR_CT" -- docker compose -f "$STACK" up -d >> "$LOG" 2>&1
      healed stack "stack services were down: ${chk}- started them again"
    fi
  fi
fi

# ---- 3. DNS: does AdGuard answer? ----
# 90 s after boot for the network to come up; two failures in a row before anything is done.
if [ "$UPTIME" -gt 90 ] && ct_running "$ADGUARD_CT"; then
  if dig +time=2 +tries=1 +short @"$ADGUARD_IP" cloudflare.com A 2>/dev/null | grep -qE "^[0-9]+.[0-9]+.[0-9]+.[0-9]+$"; then
    fails dns ok >/dev/null
  else
    # is there internet at all? if not, AdGuard is not to blame
    if ping -c1 -W2 1.1.1.1 >/dev/null 2>&1 || ping -c1 -W2 9.9.9.9 >/dev/null 2>&1; then
      n=$(fails dns bad)
      if [ "$n" -ge 2 ]; then
        if cooldown_ok dns-restart 300; then
          pct exec "$ADGUARD_CT" -- systemctl restart AdGuardHome >> "$LOG" 2>&1
          healed dns "AdGuard did not answer DNS, restarted its service"
        elif [ "$n" -ge 6 ] && cooldown_ok dns-ct 900; then
          pct reboot "$ADGUARD_CT" >> "$LOG" 2>&1
          healed dnsct "AdGuard still did not answer after a service restart, rebooted container $ADGUARD_CT"
        fi
      fi
    else
      fails dns ok >/dev/null
      log "no internet (ping 1.1.1.1 and 9.9.9.9), leaving DNS alone"
    fi
  fi
fi

# ---- 4. Host services ----
for svc in tailscaled home-bot; do
  if ! systemctl is-active --quiet "$svc"; then
    if cooldown_ok "svc-$svc" 120; then
      systemctl restart "$svc" >> "$LOG" 2>&1
      healed "svc-$svc" "$svc on the host was not running, restarted it"
    fi
  fi
done

# ---- 5. Host network: is the router reachable? ----
if [ "$UPTIME" -gt 120 ]; then
  if ping -c2 -W2 "$ROUTER_IP" >/dev/null 2>&1; then
    fails gw ok >/dev/null
  else
    n=$(fails gw bad)
    if [ "$n" -ge 3 ] && cooldown_ok gw 600; then
      ifreload -a >> "$LOG" 2>&1
      healed gw "the router ($ROUTER_IP) did not answer for 3 minutes, reloaded the host network (ifreload -a)"
    fi
  fi
fi

# keep the log small
[ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -gt 1048576 ] && tail -n 2000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
exit 0
