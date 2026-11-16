#!/bin/bash
# BT audio server - otevre na 3 minuty okno pro sparovani noveho mobilu
# Spustit ve VM btaudio:  sudo bash 12-vm-parovani.sh
#
# Mimo toto okno neni zarizeni pres Bluetooth viditelne a nove zarizeni se
# nesparuje. Uz sparovana (duveryhodna) zarizeni se pripoji kdykoli sama.

set -u
[ "$(id -u)" = 0 ] || { echo "Spust pres sudo."; exit 1; }
WINDOW=180

if ! ls /sys/class/bluetooth/hci* >/dev/null 2>&1; then
  echo "VM nevidi zadny Bluetooth adapter."; exit 1
fi

paired() { bluetoothctl devices Paired 2>/dev/null | awk '$1=="Device"{print $2}'; }

bluetoothctl power on >/dev/null
bluetoothctl pairable on >/dev/null
bluetoothctl discoverable on >/dev/null
name=$(bluetoothctl show | awk -F': ' '/Name:/{print $2; exit}')
echo "Parovani otevrene na $WINDOW s. V mobilu: Bluetooth -> hledat -> '$name'."

end=$((SECONDS + WINDOW))
while [ $SECONDS -lt $end ]; do
  # kazde nove sparovane zarizeni oznacit jako duveryhodne, aby se priste pripojilo samo
  for mac in $(paired); do
    if ! bluetoothctl info "$mac" | grep -q 'Trusted: yes'; then
      bluetoothctl trust "$mac" >/dev/null &&
        echo "Sparovano: $mac $(bluetoothctl info "$mac" | awk -F': ' '/Name:/{print $2; exit}')"
    fi
  done
  sleep 3
done

bluetoothctl discoverable off >/dev/null
bluetoothctl pairable off >/dev/null
echo "Okno zavrene. Sparovana zarizeni:"
bluetoothctl devices Paired
echo "Odebrani zarizeni: bluetoothctl remove <MAC>"
