#!/bin/bash
# BT audio server - zaznamnik stavu zvukove cesty (diagnostika)
# Spustit ve VM:  sudo bash 14-vm-monitor-instalace.sh
#
# Jednou za minutu zapise radek do /var/log/bt-audio-monitor.log:
#   stav ALSA vystupu, skutecnou rychlost odberu vzorku (ma byt 48000),
#   stav MPD, pocet chyb MPD za posledni minutu, pocet Bluetooth prenosu,
#   stari virtualniho USB radice v hodinach (kolem 149 h se projevi chyba starsiho QEMU, viz skript 15).
# Kdyz neco prestane hrat nebo zacne chrcet, je v logu videt, kdy a jak to zacalo.
#
# Dlouhy tichy zatezovy test (prehrava ticho, nic neni slyset, s radiem se smicha):
#   sudo systemd-run --unit=bt-audio-soak -p RuntimeMaxSec=72h \
#        aplay -q -D audioout -f S16_LE -r 48000 -c 2 /dev/zero
#   stav: systemctl status bt-audio-soak      konec: sudo systemctl stop bt-audio-soak

set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Spust pres sudo."; exit 1; }

cat > /usr/local/bin/bt-audio-monitor <<'EOF'
#!/bin/bash
LOG=/var/log/bt-audio-monitor.log
S=$(ls /proc/asound/card*/pcm0p/sub0/status 2>/dev/null | while read -r f; do
      [ -e "$(dirname "$(dirname "$(dirname "$f")")")/usbid" ] && { echo "$f"; break; }; done)
state=closed; rate=-
if [ -n "$S" ]; then
  state=$(awk '/^state/{print $2}' "$S"); [ -n "$state" ] || state=closed
  if [ "$state" = RUNNING ]; then
    h1=$(awk '/^hw_ptr/{print $3}' "$S"); t1=$(date +%s.%N)
    sleep 10
    h2=$(awk '/^hw_ptr/{print $3}' "$S"); t2=$(date +%s.%N)
    state=$(awk '/^state/{print $2}' "$S"); [ -n "$state" ] || state=closed
    # h2 < h1 = vystup se behem mereni otevrel znovu (pocitadlo zacalo od nuly) -> nemerit
    [ -n "$h1" ] && [ -n "$h2" ] && [ "$h2" -ge "$h1" ] && rate=$(awk -v a="$h1" -v b="$h2" -v x="$t1" -v y="$t2" 'BEGIN{printf "%.0f", (b-a)/(y-x)}')
  fi
fi
mpd=$(mpc status 2>/dev/null | sed -n 2p | awk '{print $1}'); [ -n "$mpd" ] || mpd="[stopped]"
errs=$(journalctl -u mpd --since "-1 min" --no-pager 2>/dev/null | grep -c -E "too slow|Failed" || true)
bt=$(bluealsa-cli list-pcms 2>/dev/null | grep -c a2dpsnk || true)
soak=$(systemctl is-active bt-audio-soak.service 2>/dev/null || true)
# stari virtualniho USB radice v hodinach (od posledniho resetu, jinak od startu); viz skript 15
now=$(date +%s)
if [ -e /run/bt-audio-usb-reset.stamp ]; then last=$(stat -c %Y /run/bt-audio-usb-reset.stamp); else last=$(( now - $(cut -d. -f1 /proc/uptime) )); fi
usb=$(( (now - last) / 3600 ))
line="$(date '+%F %T') pcm=$state rate=$rate mpd=$mpd mpd_err=$errs bt=$bt soak=$soak usb=${usb}h"
# rychlost mimo +-1 % znamena rozbitou zvukovou cestu
if [ "$rate" != "-" ] && { [ "$rate" -lt 47500 ] || [ "$rate" -gt 48500 ]; }; then
  line="$line ALERT-rychlost"
  systemctl stop bt-audio-soak.service 2>/dev/null || true
fi
[ "$errs" -gt 0 ] && line="$line ALERT-mpd"
echo "$line" >> "$LOG"
# drzet log do ~3 MB
[ "$(stat -c %s "$LOG")" -gt 3000000 ] && { tail -n 15000 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"; }
exit 0
EOF
chmod +x /usr/local/bin/bt-audio-monitor

cat > /etc/systemd/system/bt-audio-monitor.service <<'EOF'
[Unit]
Description=BT audio - zaznam stavu zvukove cesty

[Service]
Type=oneshot
ExecStart=/usr/local/bin/bt-audio-monitor
EOF
cat > /etc/systemd/system/bt-audio-monitor.timer <<'EOF'
[Unit]
Description=BT audio - zaznam stavu zvukove cesty kazdou minutu

[Timer]
OnCalendar=minutely
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now bt-audio-monitor.timer
systemctl start bt-audio-monitor.service
tail -n 2 /var/log/bt-audio-monitor.log
