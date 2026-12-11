#!/bin/bash
# BT audio server - instalace ridici sluzby bt-audio-daemon do VM btaudio
# Spustit ve VM (bt-audio-daemon.py musi lezet vedle skriptu):
#   sudo HA_IP=192.168.1.30 bash 13-vm-daemon-instalace.sh
#
# Sluzba:
#   - zastavi radio, kdyz mobil zacne hrat, a po dohrani ho obnovi
#   - posila stav do Home Assistantu (webhook)
#   - na portu 8377 prijima prikazy z HA (parovani, ovladani a odebrani mobilu)
#
# HA_IP       adresa Home Assistantu; bez ni sluzba bezi jen mistne (bez HA)
# WEBHOOK_ID  ID webhooku v HA; kdyz neni zadane, vygeneruje se nahodne
# Nastaveni se uklada do /etc/bt-audio.conf. Existujici soubor skript neprepisuje,
# takze opakovane spusteni jen aktualizuje program sluzby.

set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "Spust pres sudo."; exit 1; }
SRC="$(dirname "$(readlink -f "$0")")/bt-audio-daemon.py"
[ -s "$SRC" ] || { echo "Chybi $SRC"; exit 1; }

HA_IP="${HA_IP:-}"
WEBHOOK_ID="${WEBHOOK_ID:-}"

install -m 755 "$SRC" /usr/local/bin/bt-audio-daemon
python3 -m py_compile /usr/local/bin/bt-audio-daemon

if [ ! -e /etc/bt-audio.conf ]; then
  if [ -n "$HA_IP" ]; then
    [ -n "$WEBHOOK_ID" ] || WEBHOOK_ID="btaudio-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    WEBHOOK_URL="http://$HA_IP:8123/api/webhook/$WEBHOOK_ID"
    ALLOW="127.0.0.1,$HA_IP"
  else
    WEBHOOK_URL=""
    ALLOW="127.0.0.1"
    echo ">>> HA_IP neni zadane - sluzba pobezi bez Home Assistantu (da se doplnit v /etc/bt-audio.conf)"
  fi
  cat > /etc/bt-audio.conf <<CONF
# Nastaveni bt-audio-daemon. Po zmene: sudo systemctl restart bt-audio-daemon

# Kam posilat stav (webhook v Home Assistantu). Prazdne = neposilat.
# ID na konci adresy je tajne - kdo ho zna, muze do HA posilat stav.
HA_WEBHOOK_URL=$WEBHOOK_URL

# Kdo smi volat API na portu 8377 (IP oddelene carkou)
API_PORT=8377
API_ALLOW=$ALLOW

# Po dohrani z mobilu obnovit radio, ktere predtim hralo (yes/no)
RESUME_RADIO=yes
# Za jak dlouho po utichnuti mobilu (s)
RESUME_DELAY=20
# Totez po kratkem zvuku (notifikace); "kratky" = kratsi nez SHORT_PLAY sekund
RESUME_DELAY_SHORT=3
SHORT_PLAY=10

# Pusteni radia behem hrani z mobilu mobil pozastavi (yes/no)
PAUSE_PHONE_ON_RADIO=yes

# Delka parovaciho okna (s)
PAIR_WINDOW=180

# Kdyz se radio zacne zadrhavat (MPD dosla zasoba dat), znovu navazat stream (yes/no)
STUTTER_RESTART=yes

# Kdyz MPD neotevre zvukovy vystup, restartovat ho a zkusit hrat znovu (yes/no)
OUTPUT_HEAL=yes

# Pauzu radia zmenit na zastaveni - zivy stream v pauze odumre a po obnoveni
# by se prehravac zasekl (yes/no)
PAUSE_TO_STOP=yes

# Kdyz MPD prestane odpovidat na prikazy, zabit ho a spustit znovu (yes/no)
HANG_RESTART=yes
CONF
  chmod 640 /etc/bt-audio.conf
fi

cat > /etc/systemd/system/bt-audio-daemon.service <<'UNIT'
[Unit]
Description=BT audio - ridici sluzba (radio vs. Bluetooth, parovani, stav do Home Assistantu)
Wants=bluealsa.service mpd.service network-online.target
After=bluealsa.service mpd.service network-online.target

[Service]
ExecStart=/usr/local/bin/bt-audio-daemon
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable bt-audio-daemon.service
systemctl restart bt-audio-daemon.service
sleep 3
systemctl is-active bt-audio-daemon.service
curl -s -m 5 http://127.0.0.1:8377/status; echo

ID=$(sed -n 's|^HA_WEBHOOK_URL=.*/api/webhook/||p' /etc/bt-audio.conf)
if [ -n "$ID" ]; then
  echo
  echo "Do secrets.yaml v Home Assistantu patri radek:"
  echo "  btaudio_webhook_id: $ID"
fi
