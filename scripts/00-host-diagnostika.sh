#!/bin/bash
# BT audio server - diagnostika na hostiteli Proxmox
# Spustit jako root na Proxmoxu:  bash 00-host-diagnostika.sh
# Nic nemeni, jen cte. Vystup uklada do /root/bt-diag-host.txt
#
# Volitelne: OLD_VMID=<cislo> vypise i konfiguraci VM, ktera ma zvukovku ted
# (napr. stavajici Volumio), aby bylo videt, jak je zvukovka predana.

OLD_VMID="${OLD_VMID:-}"
OUT=/root/bt-diag-host.txt

{
echo "=== $(date) ==="
echo "=== PVE ==="
pveversion

echo
echo "=== USB zarizeni ==="
lsusb
echo
lsusb -t

echo
echo "=== USB zvukovky (kandidati pro SOUND_USB) ==="
for d in /sys/bus/usb/devices/*; do
  [ -e "$d/idVendor" ] || continue
  if grep -qs '^01$' "$d"/*/bInterfaceClass; then
    echo "$(cat "$d/idVendor"):$(cat "$d/idProduct")  $(cat "$d/manufacturer" 2>/dev/null) $(cat "$d/product" 2>/dev/null)"
  fi
done

echo
echo "=== Bluetooth adaptery, ktere hostitel umi inicializovat ==="
found=0
for h in /sys/class/bluetooth/hci*; do
  [ -e "$h" ] || continue
  found=1
  dev=$(readlink -f "$h/device")        # USB interface
  usb=$(dirname "$dev")                 # USB zarizeni
  vid=$(cat "$usb/idVendor" 2>/dev/null)
  pid=$(cat "$usb/idProduct" 2>/dev/null)
  echo "$(basename "$h"): $vid:$pid  $(cat "$usb/manufacturer" 2>/dev/null) $(cat "$usb/product" 2>/dev/null)"
  echo "  -> pro 10-host-vytvor-vm.sh:  BT_USB=$vid:$pid"
done
[ "$found" = 0 ] && echo "ZADNY - hostitel nevidi zadny funkcni Bluetooth adapter (viz dmesg niz)"

echo
echo "=== dmesg: bluetooth ==="
dmesg 2>/dev/null | grep -i -E 'bluetooth|btusb|hci[0-9]|rtl_bt|firmware.*bt' | tail -25

if [ -n "$OLD_VMID" ]; then
  echo
  echo "=== VM $OLD_VMID (soucasny majitel zvukovky) ==="
  qm config "$OLD_VMID"
  qm status "$OLD_VMID"
fi

echo
echo "=== Uloziste ==="
pvesm status
} 2>&1 | tee "$OUT"

echo
echo "Ulozeno do $OUT"
