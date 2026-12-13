#!/bin/bash
# Updates of everything on the home server, checked and installed only where they are compatible.
#   home-updates.sh check   what can be updated (reads only; bot: /updates)
#   home-updates.sh apply   snapshot every container, then install what is compatible, check it works, report to Telegram
#                           (bot: /updates yes; it runs in the background, ~5-10 min)
# Compatible means: Debian/Proxmox packages of the same release (no jump to a new Debian or Proxmox major version:
# do that by hand with Proxmox's upgrade guide); AdGuard Home of the same major version (its own updater keeps a
# backup, and it is rolled back if DNS stops answering); the Docker images of the monitoring stack.
# Pinned images (Speedtest Tracker) are only reported. Undo a bad update: pct rollback <CT> before_updates_<date>
# (Proxmox: CT -> Snapshots). Snapshots need storage that supports them (LVM-thin, ZFS, Ceph).
set -o pipefail
. /etc/home-alert.conf 2>/dev/null
: "${ADGUARD_CT:=111}" "${ADGUARD_IP:=192.168.1.11}" "${MONITOR_CT:=112}"
LOG=/var/log/home-updates.log
GH=https://api.github.com/repos
CTS="$ADGUARD_CT $MONITOR_CT $EXTRA_CTS"
L() { if [ "$HOME_LANG" = ru ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }

tg() { [ -n "$TG_TOKEN" ] && curl -fsS -m 15 "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
  --data-urlencode "chat_id=${TG_CHAT}" --data-urlencode "text=${1:0:4000}" >/dev/null 2>&1; }
latest() { curl -fsS -m 20 "$GH/$1/releases/latest" | jq -r .tag_name 2>/dev/null; }
apt_count() {  # apt_count [CT]
  if [ -z "$1" ]; then apt-get update -qq >/dev/null 2>&1; apt list --upgradable 2>/dev/null | grep -vc '^Listing'
  else pct exec "$1" -- sh -c 'apt-get update -qq >/dev/null 2>&1; apt list --upgradable 2>/dev/null | grep -vc "^Listing"'; fi
}
agh_now() { pct exec "$ADGUARD_CT" -- /opt/AdGuardHome/AdGuardHome --version 2>/dev/null | grep -o 'v[0-9][0-9.]*'; }
name() { pct config "$1" 2>/dev/null | sed -n 's/^hostname: //p'; }
fresh() { [ "$1" = 0 ] && L "всё свежее ✓" "up to date ✓" || L "доступно пакетов: $1" "packages to update: $1"; }

check() {
  local n agh aghl sp spl
  echo "🔄 $(L "Обновления на" "Updates as of") $(date '+%d.%m %H:%M')"
  n=$(apt_count); echo "• Proxmox ($(L сервер host)): $(fresh "$n") · $(pveversion | cut -d/ -f2)"
  for c in $CTS; do n=$(apt_count "$c"); echo "• $(name "$c") (CT $c): $(fresh "$n")"; done
  agh=$(agh_now); aghl=$(latest AdguardTeam/AdGuardHome)
  if [ -z "$aghl" ] || [ "$agh" = "$aghl" ]; then echo "• AdGuard Home $agh ✓"
  elif [ "${agh%%.*}" = "${aghl%%.*}" ]; then echo "• AdGuard Home $agh → $aghl ($(L "совместимо, поставится" "compatible, will be installed"))"
  else echo "• AdGuard Home $agh → $aghl ⚠️ $(L "новая основная версия: только вручную, сначала прочитать, что изменилось" "new major version: by hand only, read the release notes first")"; fi
  sp=$(pct exec "$MONITOR_CT" -- grep -o 'speedtest-tracker:[0-9][0-9.]*' /opt/stack/docker-compose.yml 2>/dev/null | head -1 | cut -d: -f2)
  if [ -n "$sp" ]; then
    spl=$(latest alexjustesen/speedtest-tracker); spl=${spl#v}
    if [ -n "$spl" ] && [ "$sp" != "$spl" ]; then echo "• Speedtest Tracker $sp → $spl ($(L "закреплён, меняется вручную в docker-compose.yml" "pinned, bump it by hand in docker-compose.yml"))"
    else echo "• Speedtest Tracker $sp ✓"; fi
  fi
  echo "• $(L "Остальной мониторинг (Grafana, Kuma, Prometheus…): обновляется сам раз в неделю" "Rest of the monitoring stack (Grafana, Kuma, Prometheus...): updates itself weekly")"
  [ -e /run/reboot-required ] && echo "⚠️ $(L "Сервер просит перезагрузку после обновления ядра" "The host asks for a reboot after a kernel update")"
  echo "$(L "Поставить всё совместимое: /updates yes (сначала снимки контейнеров, 5–10 минут)" "Install everything compatible: /updates yes (container snapshots first, 5-10 minutes)")"
}

apply() {
  local tag out c ok=1 agh aghl old
  tag=before_updates_$(date +%Y%m%d)
  exec >>"$LOG" 2>&1
  echo "=== $(date) apply"
  out="🔄 $(L "Обновление" "Update") $(date '+%d.%m %H:%M')"$'\n'
  for c in $CTS; do
    pct listsnapshot "$c" | grep -q "$tag" || pct snapshot "$c" "$tag" --description "home-updates.sh" >/dev/null 2>&1 || ok=0
    # keep only the newest two before_updates_ snapshots
    for old in $(pct listsnapshot "$c" | grep -o 'before_updates_[0-9]*' | sort -u | head -n -2); do pct delsnapshot "$c" "$old" >/dev/null 2>&1; done
  done
  out+="📸 $(L "Снимки контейнеров" "Container snapshots"): $([ $ok = 1 ] && echo "$tag" || L 'не все ⚠️' 'not all ⚠️')"$'\n'
  [ $ok = 1 ] || { tg "$out"$'\n'"$(L "Без снимков обновлять не стал." "No update without snapshots.")"; return 1; }
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq && apt-get -y -o Dpkg::Options::=--force-confold full-upgrade >/dev/null \
    && out+="✅ Proxmox: $(L "обновлён" "updated")"$'\n' || out+="⚠️ Proxmox: $(L "ошибка, см." "error, see") $LOG"$'\n'
  for c in $CTS; do
    pct exec "$c" -- sh -c 'export DEBIAN_FRONTEND=noninteractive; apt-get update -qq && apt-get -y -o Dpkg::Options::=--force-confold full-upgrade >/dev/null' \
      && out+="✅ $(name "$c"): $(L "пакеты обновлены" "packages updated")"$'\n' || out+="⚠️ $(name "$c"): $(L "ошибка, см." "error, see") $LOG"$'\n'
  done
  agh=$(agh_now); aghl=$(latest AdguardTeam/AdGuardHome)
  if [ -n "$aghl" ] && [ "$agh" != "$aghl" ] && [ "${agh%%.*}" = "${aghl%%.*}" ]; then
    pct exec "$ADGUARD_CT" -- sh -c 'cp -a /opt/AdGuardHome/AdGuardHome.yaml /root/AdGuardHome.yaml.before-update; /opt/AdGuardHome/AdGuardHome --update' >/dev/null 2>&1; sleep 8
    if dig +short +time=3 @"$ADGUARD_IP" google.com | grep -q .; then out+="✅ AdGuard Home $agh → $(agh_now)"$'\n'
    else pct exec "$ADGUARD_CT" -- sh -c 'cp /opt/AdGuardHome/agh-backup/AdGuardHome /opt/AdGuardHome/AdGuardHome && systemctl restart AdGuardHome'
         out+="⚠️ AdGuard Home $aghl $(L "не ответил на DNS: возвращён" "did not answer DNS: rolled back to") $agh"$'\n'; fi
  fi
  pct exec "$MONITOR_CT" -- sh -c 'cd /opt/stack && docker compose pull -q && docker compose up -d && docker image prune -f' >/dev/null 2>&1 \
    && out+="✅ Docker: $(L "образы обновлены" "images updated")"$'\n' || out+="⚠️ Docker: $(L "ошибка, см." "error, see") $LOG"$'\n'
  sleep 20
  out+="$(/usr/local/sbin/home-report.sh services 2>/dev/null)"$'\n'
  [ -e /run/reboot-required ] && out+="⚠️ $(L "Новое ядро: перезагрузите сервер, когда удобно" "New kernel: reboot the host when convenient")"$'\n'
  out+="$(L "Если что-то сломалось: Proxmox → CT → Snapshots → $tag → Rollback" "If something broke: Proxmox -> CT -> Snapshots -> $tag -> Rollback")"
  echo "$out"; tg "$out"
}

case "$1" in
  check) check ;;
  apply) apply ;;
  *) echo "usage: $0 check|apply" >&2; exit 1 ;;
esac
