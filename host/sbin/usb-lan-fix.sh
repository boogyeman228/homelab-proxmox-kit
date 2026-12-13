#!/bin/sh
# Watchdog: keep a USB LAN adapter attached to the vmbr0 bridge.
# USB NICs sometimes vanish after boot or a power glitch; this resets the USB controller and re-attaches the NIC.
# The adapter can take 20-40 s to appear at boot, and an early reset also drops other USB devices, so nothing is
# reset in the first 90 s. After 3 quick tries it keeps retrying every 5 minutes instead of giving up until a reboot.
# Settings: /etc/default/usb-lan-fix  (IF=<nic name>, PCI=<USB controller PCI address>,
#           optional USB_MNT=<mount point of a USB backup drive on the same controller, remounted after a reset>)
[ -r /etc/default/usb-lan-fix ] && . /etc/default/usb-lan-fix
IF=${IF:?set IF in /etc/default/usb-lan-fix}
PCI=${PCI:?set PCI in /etc/default/usb-lan-fix}
USB_MNT=${USB_MNT:-}
miss=0
remount=0
while true; do
  sleep 15
  if [ -e /sys/class/net/$IF ]; then
    miss=0
    ip link show $IF | grep -q 'master vmbr0' || { echo "usb-lan-fix: attaching $IF" > /dev/kmsg; ifreload -a; }
  elif [ "$(cut -d. -f1 /proc/uptime)" -ge 90 ]; then
    miss=$((miss+1))
    if [ $miss -le 3 ] || [ $((miss % 20)) -eq 0 ]; then
      echo "usb-lan-fix: $IF missing, resetting USB (try $miss)" > /dev/kmsg
      echo $PCI > /sys/bus/pci/drivers/xhci_hcd/unbind; sleep 2
      echo $PCI > /sys/bus/pci/drivers/xhci_hcd/bind
      remount=1
    fi
  fi
  # a USB backup drive drops out together with the controller: mount it again (needs an fstab entry) once it's back
  if [ $remount -eq 1 ] && [ -n "$USB_MNT" ]; then
    mountpoint -q "$USB_MNT" || mount "$USB_MNT" 2>/dev/null
    if mountpoint -q "$USB_MNT"; then echo "usb-lan-fix: $USB_MNT is mounted" > /dev/kmsg; remount=0; fi
  fi
done
