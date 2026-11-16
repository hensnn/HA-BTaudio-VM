#!/bin/bash
# BT audio server - vytvori na Proxmoxu novou VM "btaudio" (Debian 13)
# Spustit jako root na Proxmoxu, napr.:
#   SOUND_USB=08bb:2902 bash 10-host-vytvor-vm.sh
#
# Co dela:
#   - stahne oficialni Debian 13 cloud image (varianta "generic" - ma ovladace
#     pro USB zvuk a Bluetooth, varianta "genericcloud" je NEMA) a overi SHA512
#   - vytvori VM, naimportuje disk, nastavi cloud-init (uzivatel + SSH klic + sit)
#   - prida USB passthrough zvukovky a Bluetooth donglu
# VM NESPOUSTI. Pokud zvukovku ted pouziva jina VM, prepnuti je rucni krok na konci.
#
# Nastaveni pres promenne prostredi:
#   SOUND_USB  VID:PID USB zvukovky (povinne; vypise 00-host-diagnostika.sh)
#   BT_USB     VID:PID Bluetooth donglu (prazdne = prvni adapter, ktery hostitel umi inicializovat)
#   VMID, NAME, STORAGE, BRIDGE, MEMORY, DISK, CIUSER
#   IPCONF     "ip=dhcp" (vychozi) nebo "ip=192.168.1.20/24,gw=192.168.1.1"
#   SSHKEY     verejny SSH klic, kterym se budes do VM prihlasovat
#   OLD_VMID   VM, ktera ma zvukovku ted (jen pro napovedu na konci)

set -euo pipefail

VMID="${VMID:-140}"
NAME="${NAME:-btaudio}"
STORAGE="${STORAGE:-local-lvm}"
BRIDGE="${BRIDGE:-vmbr0}"
IPCONF="${IPCONF:-ip=dhcp}"
CIUSER="${CIUSER:-btaudio}"
SSHKEY="${SSHKEY:-/root/btaudio-key.pub}"
SOUND_USB="${SOUND_USB:-}"
BT_USB="${BT_USB:-}"
OLD_VMID="${OLD_VMID:-}"
MEMORY="${MEMORY:-768}"
DISK="${DISK:-8G}"
WORK=/var/tmp/btaudio
IMG=debian-13-generic-amd64.qcow2
URL=https://cloud.debian.org/images/cloud/trixie/latest

[ "$(id -u)" = 0 ] || { echo "Spust jako root na Proxmoxu."; exit 1; }
command -v qm >/dev/null || { echo "Tohle neni Proxmox (chybi qm)."; exit 1; }

if [ -z "$SOUND_USB" ]; then
  echo "Chybi SOUND_USB=VID:PID (USB zvukovka). Kandidati podle lsusb:"
  lsusb | grep -i -E 'audio|sound|codec' || lsusb
  exit 1
fi
if qm config "$VMID" >/dev/null 2>&1 || pct config "$VMID" >/dev/null 2>&1; then
  echo "VMID $VMID uz existuje. Zvol jine: VMID=141 bash $0"; exit 1
fi
pvesm status -storage "$STORAGE" >/dev/null || { echo "Uloziste $STORAGE neexistuje (nastav STORAGE=...)."; exit 1; }
[ -s "$SSHKEY" ] || { echo "Chybi verejny SSH klic $SSHKEY (zkopiruj ho z PC, viz README)."; exit 1; }

# ---------- Bluetooth dongle ----------
if [ -z "$BT_USB" ]; then
  for h in /sys/class/bluetooth/hci*; do
    [ -e "$h" ] || continue
    usb=$(dirname "$(readlink -f "$h/device")")
    BT_USB="$(cat "$usb/idVendor"):$(cat "$usb/idProduct")"
    echo "Nalezen Bluetooth adapter $BT_USB ($(cat "$usb/product" 2>/dev/null || true))"
    break
  done
fi
[ -n "$BT_USB" ] || echo "POZOR: Bluetooth dongle nenalezen - VM vznikne bez nej, pridas ho pozdeji: qm set $VMID -usb1 host=VID:PID"

# ---------- image ----------
mkdir -p "$WORK"
cd "$WORK"
echo ">>> stahuji $IMG"
wget -c -q --show-progress "$URL/$IMG"
wget -q -O SHA512SUMS "$URL/SHA512SUMS"
grep " $IMG\$" SHA512SUMS | sha512sum -c -

# ---------- VM ----------
echo ">>> vytvarim VM $VMID ($NAME)"
qm create "$VMID" --name "$NAME" --ostype l26 \
  --memory "$MEMORY" --cores 1 --cpu x86-64-v2-AES \
  --net0 "virtio,bridge=$BRIDGE" --scsihw virtio-scsi-single \
  --agent 1 --serial0 socket --onboot 0 \
  --description "BT audio server: Bluetooth A2DP prijimac + MPD (internetova radia)"
qm set "$VMID" --scsi0 "$STORAGE:0,import-from=$WORK/$IMG,discard=on,ssd=1"
qm disk resize "$VMID" scsi0 "$DISK"
qm set "$VMID" --ide2 "$STORAGE:cloudinit" --boot order=scsi0
# klic zkopirovany z Windows mohl mit konce radku CRLF
tr -d '\r' < "$SSHKEY" > "$WORK/sshkey.pub"
qm set "$VMID" --ciuser "$CIUSER" --sshkeys "$WORK/sshkey.pub" --ipconfig0 "$IPCONF"
qm set "$VMID" --usb0 "host=$SOUND_USB"
[ -n "$BT_USB" ] && qm set "$VMID" --usb1 "host=$BT_USB"

echo
echo "=== VM $VMID vytvorena (zatim vypnuta) ==="
qm config "$VMID" | grep -E '^(name|memory|cores|net0|scsi0|usb|ipconfig0|ciuser)'
MAC=$(qm config "$VMID" | awk -F'[=,]' '/^net0:/{print $2}')
cat <<EOF

Sit nove VM: $IPCONF
  MAC adresa: $MAC
  Pri DHCP si ted v routeru zarezervuj pro tuto MAC adresu pevnou IP -
  jeste PRED prvnim startem VM, at ji dostane hned napoprve.
  Prvni start trva 1-2 minuty (cloud-init). Prihlaseni: ssh $CIUSER@<IP>

Spusteni:
EOF
if [ -n "$OLD_VMID" ]; then
  cat <<EOF
  qm shutdown $OLD_VMID            # dosavadni VM pusti zvukovku
  qm set $OLD_VMID --onboot 0      # at se po restartu serveru nepere o zvukovku
EOF
else
  echo "  (zvukovku smi mit jen jedna bezici VM - pripadnou dosavadni nejdriv vypni)"
fi
cat <<EOF
  qm start $VMID
  qm set $VMID --onboot 1
EOF
[ -n "$OLD_VMID" ] && echo && echo "Navrat k puvodni VM kdykoli: qm shutdown $VMID && qm start $OLD_VMID"
exit 0
