#!/bin/sh
# Tailscale -> home LAN: SNAT to the server LAN IP so containers reply back via the server
# (default MASQUERADE picked 100.x in the PVE bridge conntrack zone, replies went to the router and were lost).
# Settings: LAN_CIDR and HOST_IP in /etc/home-alert.conf
. /etc/home-alert.conf 2>/dev/null
R="-m mark --mark 0x40000/0xff0000 -d ${LAN_CIDR:-192.168.1.0/24} -j SNAT --to-source ${HOST_IP:-192.168.1.10} -m comment --comment ts-lan-snat"
case "$1" in
 off) iptables -t nat -D POSTROUTING $R 2>/dev/null ;;
 *) iptables -t nat -C POSTROUTING $R 2>/dev/null || iptables -t nat -I POSTROUTING 1 $R ;;
esac
