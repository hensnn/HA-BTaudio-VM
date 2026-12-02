#!/bin/bash
# BT audio server - pravidelny reset virtualniho USB radice (obchazi chybu QEMU)
# Spustit ve VM:  sudo bash 15-vm-usb-reset-instalace.sh
#
# PROC: QEMU pred verzemi 11.0.5 / 11.1.2 ma chybu v emulaci radice xHCI. Zhruba
# 6,2 dne (2^32 mikroramcu po 125 us) po startu radice prestane casovat izochronni
# prenosy. Zvuk pak chrci a zadrhava se (radio i Bluetooth), MPD hlasi
# "snd_pcm_poll_descriptors() failed: Broken pipe" a pomuze az restart VM.
# Oprava v QEMU: commit bfb82d57 "hw/usb/hcd-xhci: fix interval alignment after
# MFINDEX passes 2^32". Na Proxmoxu staci aktualizovat (pve-qemu-kvm >= 11.1.2
# nebo >= 11.0.5) a VM vypnout a zapnout - pak tenhle skript neni potreba.
#
# CO DELA: jednou denne (04:40) zkontroluje stari radice. Kdyz je starsi nez
# USB_RESET_DAYS dni (vychozi 4) a nic nehraje ani neni pripojeny mobil, radic
# ve VM odpoji a znovu pripoji. Trva to asi 5 sekund, pocitadlo v QEMU se tim
# vynuluje. Zvukovka i Bluetooth dongle se nactou znovu, hlasitost zustane.
#
# Rucne:   sudo bt-audio-usb-reset --force     (hned, i kdyz neco hraje)
# Vypnuti: USB_RESET_DAYS=0 v /etc/bt-audio.conf, nebo systemctl disable --now bt-audio-usb-reset.timer
# Stejny skript vola i ridici sluzba, kdyz zvukovy vystup selze a restart MPD nepomuze.

set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Spust pres sudo."; exit 1; }

cat > /usr/local/bin/bt-audio-usb-reset <<'EOF'
#!/bin/bash
# Reset USB radice, na kterem visi zvukovka. Viz 15-vm-usb-reset-instalace.sh.
set -u
FORCE=0; [ "${1:-}" = "--force" ] && FORCE=1
STAMP=/run/bt-audio-usb-reset.stamp
DAYS=$(sed -n 's/^USB_RESET_DAYS=\([0-9]*\).*/\1/p' /etc/bt-audio.conf 2>/dev/null | tail -n 1)
DAYS=${DAYS:-4}
say() { logger -t bt-audio-usb-reset -- "$*"; echo "$*"; }

# stari radice = cas od posledniho resetu, jinak od startu systemu
now=$(date +%s)
if [ -e "$STAMP" ]; then last=$(stat -c %Y "$STAMP"); else last=$(( now - $(cut -d. -f1 /proc/uptime) )); fi
age=$(( now - last ))

if [ "$FORCE" = 0 ]; then
  [ "$DAYS" -gt 0 ] || exit 0
  [ "$age" -ge $(( DAYS * 86400 )) ] || exit 0
  if mpc status 2>/dev/null | grep -q '^\[playing\]'; then say "preskakuji: hraje radio"; exit 0; fi
  if bluealsa-cli list-pcms 2>/dev/null | grep -q .; then say "preskakuji: je pripojeny mobil"; exit 0; fi
  if grep -qs RUNNING /proc/asound/card*/pcm*p/sub*/status; then say "preskakuji: zvukovy vystup bezi"; exit 0; fi
fi

# PCI zarizeni radice: podle USB zvukovky, jinak vsechny radice xHCI
DEVS=""
for u in /proc/asound/card*/usbid; do
  [ -e "$u" ] || continue
  n=$(basename "$(dirname "$u")")
  p=$(readlink -f "/sys/class/sound/$n/device" | sed -n -E 's#.*/([0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9a-f])/usb[0-9]+/.*#\1#p')
  [ -n "$p" ] && DEVS="$DEVS $p"
done
if [ -z "$DEVS" ]; then
  for d in /sys/bus/pci/drivers/xhci_hcd/0000:*; do [ -e "$d" ] && DEVS="$DEVS $(basename "$d")"; done
fi
DEVS=$(echo $DEVS | tr ' ' '\n' | sort -u)
[ -n "$DEVS" ] || { say "zadny USB radice nenalezen"; exit 1; }

cards=$(grep -c USB-Audio /proc/asound/cards 2>/dev/null || true)
hcis=$(ls /sys/class/bluetooth 2>/dev/null | grep -c '^hci' || true)
[ "$cards" -gt 0 ] && alsactl store 2>/dev/null   # aby se po nacteni vratila stejna hlasitost

say "reset USB radice ($(echo $DEVS)), stari $(( age / 3600 )) h"
for d in $DEVS; do
  drv=$(readlink -f "/sys/bus/pci/devices/$d/driver" 2>/dev/null) || continue
  [ -n "$drv" ] && [ -e "$drv/unbind" ] || continue
  echo "$d" > "$drv/unbind"; sleep 2; echo "$d" > "$drv/bind"
done

ok=0
for i in $(seq 1 40); do
  c=$(grep -c USB-Audio /proc/asound/cards 2>/dev/null || true)
  h=$(ls /sys/class/bluetooth 2>/dev/null | grep -c '^hci' || true)
  if [ "$c" -ge "$cards" ] && [ "$c" -gt 0 ] && [ "$h" -ge "$hcis" ]; then ok=1; break; fi
  sleep 1
done
sleep 2
touch "$STAMP"
# MPD drzi otevreny regulator hlasitosti stare karty - bez restartu by hlasitost nesla ovladat
systemctl restart bluealsa-aplay.service mpd.service 2>/dev/null
if [ "$ok" = 1 ]; then say "hotovo: zvukovka i Bluetooth jsou zpet"; else say "POZOR: po resetu chybi zvukovka nebo Bluetooth (karty $c/$cards, hci $h/$hcis)"; exit 1; fi
EOF
chmod +x /usr/local/bin/bt-audio-usb-reset

cat > /etc/systemd/system/bt-audio-usb-reset.service <<'EOF'
[Unit]
Description=BT audio - reset virtualniho USB radice (chyba QEMU po 6 dnech behu)

[Service]
Type=oneshot
ExecStart=/usr/local/bin/bt-audio-usb-reset
EOF
cat > /etc/systemd/system/bt-audio-usb-reset.timer <<'EOF'
[Unit]
Description=BT audio - denni kontrola stari USB radice

[Timer]
OnCalendar=*-*-* 04:40
AccuracySec=1min

[Install]
WantedBy=timers.target
EOF

grep -q '^USB_RESET_DAYS=' /etc/bt-audio.conf 2>/dev/null || cat >> /etc/bt-audio.conf <<'EOF'

# Reset virtualniho USB radice, kdyz je starsi nez tolik dni a nic nehraje (0 = vypnuto).
# Obchazi chybu QEMU < 11.0.5 / 11.1.2, viz 15-vm-usb-reset-instalace.sh.
USB_RESET_DAYS=4
EOF

systemctl daemon-reload
systemctl enable --now bt-audio-usb-reset.timer
systemctl list-timers bt-audio-usb-reset.timer --no-pager | sed -n 1,2p
echo "Nainstalovano. Rucni reset: sudo bt-audio-usb-reset --force"
