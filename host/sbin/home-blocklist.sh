#!/bin/bash
# Drops traffic from known scanners and attackers before it reaches the server or any container.
#   home-blocklist.sh update   -> download fresh lists, swap them in (old set stays if downloads fail)
#   home-blocklist.sh restore  -> load the last saved list (boot, no network needed) and add the rules
#   home-blocklist.sh status   -> entries, age of the list, packets dropped
#   home-blocklist.sh off      -> remove the rules (the set stays)
# Lists: Spamhaus DROP, DShield top blocks, blocklist.de (attackers of the last 48 h), CINS Army.
# Private, Tailscale and reserved ranges are never blocked. Rules live in the raw table, outside pve-firewall.
set -u
SET=home-block
DIR=/var/lib/home-blocklist
LIST=$DIR/list.txt
MIN=1000            # fewer entries than this = something went wrong, keep the old list
. /etc/home-alert.conf 2>/dev/null
LAN_CIDR=${LAN_CIDR:-192.168.1.0/24}
# Optional: rate-limit new connections to a forwarded torrent port (set both in /etc/home-alert.conf)
TORRENT_IP=${TORRENT_IP:-}
TORRENT_PORT=${TORRENT_PORT:-}
mkdir -p "$DIR"

rules_add() {
  ipset create "$SET" hash:net family inet maxelem 262144 -exist
  iptables -t raw -C PREROUTING -m set --match-set "$SET" src -m comment --comment home-blocklist -j DROP 2>/dev/null ||
    iptables -t raw -I PREROUTING 1 -m set --match-set "$SET" src -m comment --comment home-blocklist -j DROP
  # Torrent port: at most 20 new TCP connections a minute from one internet address (burst 40). Real peers need 1-2.
  [ -n "$TORRENT_IP" ] && [ -n "$TORRENT_PORT" ] || return 0
  local lim=(! -s "$LAN_CIDR" -d "$TORRENT_IP" -p tcp --dport "$TORRENT_PORT" --syn
             -m hashlimit --hashlimit-name torrent-syn --hashlimit-mode srcip
             --hashlimit-above 20/min --hashlimit-burst 40 -m comment --comment home-torrent-limit -j DROP)
  iptables -t raw -C PREROUTING "${lim[@]}" 2>/dev/null || iptables -t raw -A PREROUTING "${lim[@]}"
}

rules_del() {
  while iptables -t raw -S PREROUTING | grep -q 'home-blocklist\|home-torrent-limit'; do
    n=$(iptables -t raw -L PREROUTING --line-numbers -n | grep -m1 'home-blocklist\|home-torrent-limit' | awk '{print $1}')
    iptables -t raw -D PREROUTING "$n"
  done
}

load() {  # load FILE: build a temporary set and swap it in atomically
  local tmp="$SET-new"
  ipset create "$tmp" hash:net family inet maxelem 262144 -exist
  ipset flush "$tmp"
  sed "s/^/add $tmp /" "$1" | ipset restore -exist
  ipset create "$SET" hash:net family inet maxelem 262144 -exist
  ipset swap "$tmp" "$SET"
  ipset destroy "$tmp"
}

fetch() {
  local raw="$DIR/raw.txt" got=0
  : > "$raw"
  curl -fsS --max-time 60 https://www.spamhaus.org/drop/drop_v4.json | jq -r 'select(.cidr) | .cidr' >> "$raw" 2>/dev/null && got=$((got+1))
  curl -fsS --max-time 60 https://feeds.dshield.org/block.txt | awk '/^[0-9]/ {print $1"/"$3}' >> "$raw" && got=$((got+1))
  curl -fsS --max-time 60 https://lists.blocklist.de/lists/all.txt >> "$raw" && got=$((got+1))
  curl -fsS --max-time 60 https://cinsscore.com/list/ci-badguys.txt >> "$raw" && got=$((got+1))
  [ "$got" -ge 2 ] || { echo "only $got of 4 lists downloaded" >&2; return 1; }
  # keep valid public IPv4 only; never block home, Tailscale, reserved ranges or our own address
  local own; own=$(curl -4 -fsS --max-time 10 https://ifconfig.me 2>/dev/null || true)
  python3 - "$raw" "$own" "$LAN_CIDR" > "$DIR/new.txt" <<'EOF'
import ipaddress, sys
own = sys.argv[2].strip()
keep = [ipaddress.ip_network(n) for n in (sys.argv[3], "100.64.0.0/10")]
out = set()
for line in open(sys.argv[1], errors="ignore"):
    s = line.split("#")[0].split(";")[0].strip()
    if not s:
        continue
    try:
        n = ipaddress.ip_network(s, strict=False)
    except ValueError:
        continue
    if n.version != 4 or not n.is_global or n.prefixlen < 8:
        continue
    if any(n.overlaps(k) for k in keep):
        continue
    if own and n.overlaps(ipaddress.ip_network(own + "/32")):
        continue
    out.add(str(n))
print("\n".join(sorted(out)))
EOF
  local count; count=$(grep -c . "$DIR/new.txt")
  [ "$count" -ge "$MIN" ] || { echo "too few entries ($count)" >&2; return 1; }
  mv "$DIR/new.txt" "$LIST"
}

case "${1:-status}" in
  update)
    if fetch; then load "$LIST"; rules_add; echo "home-blocklist: $(ipset list "$SET" -t | awk '/entries/ {print $NF}') entries"
    else [ -s "$LIST" ] && { ipset list "$SET" -n >/dev/null 2>&1 || load "$LIST"; rules_add; }; exit 1; fi ;;
  restore)
    [ -s "$LIST" ] && load "$LIST"; rules_add ;;
  off)
    rules_del ;;
  status)
    n=$(ipset list "$SET" -t 2>/dev/null | awk '/entries/ {print $NF}')
    age=-1; [ -s "$LIST" ] && age=$(( ($(date +%s) - $(stat -c %Y "$LIST")) / 3600 ))
    pk=$(iptables -t raw -L PREROUTING -v -x -n | awk '/home-blocklist/ {print $1}')
    tl=$(iptables -t raw -L PREROUTING -v -x -n | awk '/home-torrent-limit/ {print $1}')
    echo "entries=${n:-0} list_age_hours=$age dropped_packets=${pk:-none} torrent_limit_drops=${tl:-none}" ;;
  *) echo "usage: $0 update|restore|status|off" >&2; exit 2 ;;
esac
