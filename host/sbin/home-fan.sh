#!/bin/bash
# Fan by temperature, for Lenovo IdeaPads (ideapad_laptop exposes fan_mode). At HOT (75 °C by default; most laptop
# CPUs allow 100 °C) the fan goes to the strongest mode (fan_mode 4), and back to standard (1) once the CPU stayed
# under COOL (68 °C) for a minute. The /fan profile of the bot still decides: quiet keeps the silent fan (0).
# Does nothing on hardware without fan_mode. Log: journalctl -t home-fan.
# Undo: systemctl disable --now home-fan; /usr/local/sbin/home-control.sh fan apply
HOT=${HOT:-75}; COOL=${COOL:-68}; COOL_HOLD=60
FAN=/sys/bus/platform/devices/VPC2004:00/fan_mode
CONF=/etc/default/home-thermal   # written by home-control.sh (/fan)
STATE=/run/home-fan    # "max" or "normal", for the bot and the reports
pkg() { local z; for z in /sys/class/thermal/thermal_zone*; do [ "$(cat $z/type 2>/dev/null)" = x86_pkg_temp ] && { echo $(( $(cat $z/temp) / 1000 )); return; }; done; echo 0; }
set_fan() { [ -w "$FAN" ] && echo "$1" > "$FAN" 2>/dev/null; }
mode=""; cool_since=0
while :; do
  PROFILE=balanced; [ -r "$CONF" ] && . "$CONF"
  t=$(pkg); now=$(date +%s)
  if [ "$PROFILE" = quiet ]; then
    mode=""; rm -f "$STATE"
  elif [ "$t" -ge "$HOT" ]; then
    cool_since=0
    if [ "$mode" != max ]; then set_fan 4; mode=max; echo max > "$STATE"; logger -t home-fan "CPU ${t} °C: fan to maximum"; fi
  elif [ "$t" -le "$COOL" ]; then
    [ "$cool_since" = 0 ] && cool_since=$now
    if [ "$mode" != normal ] && [ $((now - cool_since)) -ge $COOL_HOLD -o -z "$mode" ]; then
      set_fan 1; [ "$mode" = max ] && logger -t home-fan "CPU ${t} °C for a minute: fan back to standard"
      mode=normal; echo normal > "$STATE"
    fi
  else
    cool_since=0
  fi
  sleep 5
done
