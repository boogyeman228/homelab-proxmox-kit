#!/bin/bash
# Called by fail2ban when an address gets banned: tells the owner in Telegram.
# Usage: home-f2b-notify.sh <jail> <ip> <failures> <bantime-seconds>
. /etc/home-alert.conf
jail=$1; ip=$2; fails=${3:-?}; secs=${4:-900}
mins=$(( secs / 60 ))
case "$jail" in
  sshd) what_ru="SSH"; what_en="SSH" ;;
  proxmox) what_ru="панель Proxmox"; what_en="the Proxmox panel" ;;
  *) what_ru=$jail; what_en=$jail ;;
esac
if [ "${HOME_LANG:-en}" = ru ]; then
  text="🛡 Защита: адрес ${ip} заблокирован на ${mins} мин.
Причина: неверные попытки входа (${what_ru}), подряд: ${fails}.
Если это вы ошиблись паролем, снять блокировку: /unban ${ip}"
else
  text="🛡 Protection: ${ip} is banned for ${mins} min.
Reason: failed logins (${what_en}), in a row: ${fails}.
If that was you, lift the ban: /unban ${ip}"
fi
curl -fsS -m 15 "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
  --data-urlencode "chat_id=${TG_CHAT}" --data-urlencode "text=${text}" >/dev/null 2>&1 || true
