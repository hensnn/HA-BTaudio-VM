#!/bin/bash
# BT audio server - instalace uvnitr nove VM "btaudio" (Debian 13 trixie)
# Spustit ve VM:  sudo bash 11-vm-instalace.sh
#
# Co nastavi:
#   ALSA      /etc/asound.conf - dmix nad USB zvukovkou na 48 kHz (MPD i Bluetooth muzou hrat soucasne)
#   MPD       prehravac internetovych radii, port 6600 otevreny do LAN (ovlada ho Home Assistant)
#   BlueZ     jmeno zarizeni, parovani bez PINu jen v casovem okne
#   bluealsa  A2DP sink + bluealsa-aplay do ALSA
# Vse z balicku Debianu, nic se nepreklada. Skript jde pustit opakovane.
# Ridici sluzbu (prepinani radio/Bluetooth, parovani z HA) instaluje 13-vm-daemon-instalace.sh.
#
# Zvukove nastaveni je prevzate z Volumia, kde tahle levna C-Media zvukovka hrala ciste:
#   - vse se prevzorkuje na 48 kHz (MPD kvalitnim soxr, Bluetooth pres speexrate_best)
#   - hlasitost je hardwarova (regulator "Speaker" zvukovky), ne softwarova
#   - normalizace hlasitosti v MPD

set -euo pipefail

BT_NAME="${BT_NAME:-BTaudio}"     # jmeno, ktere uvidi mobil v Bluetooth
CARD="${CARD:-}"                 # ALSA id zvukovky; prazdne = prvni USB-Audio karta
# Zeslabeni radia v dB (0 az -40). Regulator hlasitosti zvukovky je spolecny pro radio i mobil;
# kdyz je mobil proti radiu potichu, zeslab radio (napr. RADIO_GAIN_DB=-20).
# Prazdne = pri opakovanem spusteni nechat dosavadni hodnotu, pri prvni instalaci 0.
RADIO_GAIN_DB="${RADIO_GAIN_DB:-}"

[ "$(id -u)" = 0 ] || { echo "Spust pres sudo."; exit 1; }
. /etc/os-release
[ "${VERSION_ID:-}" = "13" ] || echo "POZOR: skript je psany pro Debian 13, tady je ${PRETTY_NAME:-?}. Pokracuji."

# ---------- balicky ----------
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  alsa-utils libasound2-plugins mpd mpc bluez bluez-alsa-utils bluez-tools qemu-guest-agent curl
systemctl enable --now qemu-guest-agent 2>/dev/null || true

# ---------- firmware pro Realtek dongle (0bda:8771 = RTL8761BU) ----------
# Bez souboru rtl_bt/rtl8761bu_fw.bin se adapter neinicializuje. Balicek firmware-realtek
# je v komponente non-free-firmware, kterou cloud image nemusi mit zapnutou.
if [ ! -e /lib/firmware/rtl_bt/rtl8761bu_fw.bin ]; then
  if [ -e /etc/apt/sources.list.d/debian.sources ]; then
    sed -i '/^Components:/{/non-free-firmware/!s/$/ non-free-firmware/}' /etc/apt/sources.list.d/debian.sources
  fi
  if [ -s /etc/apt/sources.list ]; then
    sed -i '/^deb /{/non-free-firmware/!s/$/ non-free-firmware/}' /etc/apt/sources.list
  fi
  apt-get update
  if apt-get install -y --no-install-recommends firmware-realtek; then
    # adapter, ktery pri startu firmware nenasel, nacist znovu
    modprobe -r btusb 2>/dev/null || true
    modprobe btusb 2>/dev/null || true
    sleep 3
  else
    echo ">>> POZOR: firmware-realtek se nepodarilo nainstalovat - Realtek dongle nepojede"
  fi
fi

# ---------- zvukovka ----------
if [ -z "$CARD" ]; then
  CARD=$(awk '/USB-Audio/{gsub(/[\[\]:]/,"",$2); print $2; exit}' /proc/asound/cards)
fi
if [ -z "$CARD" ] || ! grep -q "\[$CARD *\]" /proc/asound/cards; then
  echo "USB zvukovka ve VM neni videt. /proc/asound/cards:"
  cat /proc/asound/cards
  echo "Ma tahle VM predanou zvukovku (usb0 host=VID:PID) a nedrzi ji jina bezici VM? Pak VM restartuj a pust skript znovu."
  exit 1
fi
echo ">>> zvukovka: $CARD"

FIRST_INSTALL=1; grep -q "rate 48000" /etc/asound.conf 2>/dev/null && FIRST_INSTALL=0

# zeslabeni radia: dB -> nasobitel pro ALSA (0 dB = 1.000, -20 dB = 0.100)
RADIO_COEF=""
if [ -z "$RADIO_GAIN_DB" ]; then
  RADIO_COEF=$(awk '/^pcm\.radioout/{f=1} f && /ttable\.0\.0/{print $2; exit}' /etc/asound.conf 2>/dev/null || true)
fi
if [ -z "$RADIO_COEF" ]; then
  RADIO_COEF=$(awk -v d="${RADIO_GAIN_DB:-0}" 'BEGIN{ d += 0; if (d > 0) d = 0; if (d < -40) d = -40; printf "%.3f", exp(d / 20 * log(10)) }')
fi
echo ">>> zeslabeni radia: nasobitel $RADIO_COEF"

cat > /etc/asound.conf <<EOF
# Vygenerovano skriptem bt-audio (11-vm-instalace.sh)
# dmix: vic programu (MPD, Bluetooth) muze hrat do jedne zvukovky zaroven.
# Karta jede vzdy na 48 kHz - na 44,1 kHz tahle zvukovka sumi.
pcm.audiodmix {
    type dmix
    ipc_key 20261116
    ipc_perm 0666
    slave {
        pcm "hw:$CARD,0"
        rate 48000
        format S16_LE
        channels 2
        period_size 1024
        buffer_size 8192
    }
}
pcm.audioout {
    type plug
    slave.pcm "audiodmix"
    # kvalitni prevod 44,1 -> 48 kHz pro Bluetooth (z balicku libasound2-plugins)
    rate_converter "speexrate_best"
}
# Cesta radia (MPD): pevne zeslabeni pred smichanim s Bluetooth.
# Nasobitel: 1.000 = bez zeslabeni, 0.316 = -10 dB, 0.100 = -20 dB. Po zmene: systemctl restart mpd
pcm.radioout {
    type plug
    slave.pcm "audiodmix"
    rate_converter "speexrate_best"
    ttable.0.0 $RADIO_COEF
    ttable.1.1 $RADIO_COEF
}
pcm.!default {
    type plug
    slave.pcm "audiodmix"
    rate_converter "speexrate_best"
}
ctl.!default {
    type hw
    card "$CARD"
}
EOF

# Hlasitost: hardwarovy regulator "Speaker" ridi MPD (a tim Home Assistant).
# Pri prvni instalaci ho nastavit na hodnotu z Volumia (83 ze 151 = -12,8 dB), ne naplno.
# Odposlech mikrofonu do vystupu musi byt vypnuty - jinak sumi.
amixer -q -c "$CARD" cset name='Mic Playback Switch' off 2>/dev/null || true
if [ "$FIRST_INSTALL" = 1 ]; then
  amixer -q -c "$CARD" cset name='Speaker Playback Volume' 83,83 2>/dev/null || true
fi
amixer -q -c "$CARD" cset name='Speaker Playback Switch' on 2>/dev/null || true
alsactl store 2>/dev/null || true

# ---------- MPD ----------
echo ">>> MPD"
[ -e /etc/mpd.conf ] && [ ! -e /etc/mpd.conf.pred-bt-audio ] && cp -a /etc/mpd.conf /etc/mpd.conf.pred-bt-audio
cat > /etc/mpd.conf <<EOF
# Vygenerovano skriptem bt-audio (11-vm-instalace.sh)
music_directory     "/var/lib/mpd/music"
playlist_directory  "/var/lib/mpd/playlists"
db_file             "/var/lib/mpd/tag_cache"
state_file          "/var/lib/mpd/state"
sticker_file        "/var/lib/mpd/sticker.sql"
user                "mpd"
port                "6600"
# po restartu nezacne samo hrat
restore_paused      "yes"
auto_update         "no"

# nastaveni prevzate z Volumia
volume_normalization "yes"
audio_buffer_size    "8192"

input {
    plugin "curl"
}

# vse prevzorkovat na 48 kHz kvalitnim soxr (zvukovka na 44,1 kHz sumi)
resampler {
    plugin  "soxr"
    quality "high"
    threads "1"
}

audio_output {
    type          "alsa"
    name          "USB zvukovka"
    device        "radioout"
    format        "48000:16:2"
    # hardwarova hlasitost primo na zvukovce - plati pro radio i Bluetooth
    mixer_type    "hardware"
    mixer_device  "hw:$CARD"
    mixer_control "Speaker"
}
EOF

# Debian pousti MPD pres systemd socket jen na localhost - otevrit port 6600 do LAN
mkdir -p /etc/systemd/system/mpd.socket.d
cat > /etc/systemd/system/mpd.socket.d/bt-audio.conf <<'EOF'
[Socket]
ListenStream=
ListenStream=%t/mpd/socket
ListenStream=6600
EOF

# ukazkova oblibena radia - v Home Assistantu se objevi jako "zdroje" prehravace.
# Dalsi pridas souborem /var/lib/mpd/playlists/<Nazev>.m3u s adresou streamu.
PL=/var/lib/mpd/playlists
mkdir -p "$PL"
radio() { [ -e "$PL/$1.m3u" ] || printf '%s\n' "$2" > "$PL/$1.m3u"; }
radio "CRo Radiozurnal" "https://rozhlas.stream/radiozurnal_mp3_128.mp3"
radio "CRo Dvojka"      "https://rozhlas.stream/dvojka_mp3_128.mp3"
radio "CRo Vltava"      "https://rozhlas.stream/vltava_mp3_128.mp3"
chown -R mpd:audio "$PL"

# ---------- Bluetooth ----------
echo ">>> Bluetooth"
[ -e /etc/bluetooth/main.conf ] && [ ! -e /etc/bluetooth/main.conf.pred-bt-audio ] && cp -a /etc/bluetooth/main.conf /etc/bluetooth/main.conf.pred-bt-audio
cat > /etc/bluetooth/main.conf <<EOF
# Vygenerovano skriptem bt-audio (11-vm-instalace.sh)
[General]
Name = $BT_NAME
# jen klasicky Bluetooth (zvuk); BLE nechavame ESP32 proxy v Home Assistantu
ControllerMode = bredr
# 0x200414 = sluzba Audio, trida Audio/Video, reproduktor
Class = 0x200414
# viditelnost a parovani se samy vypnou po 3 minutach (okno otevira 12-vm-parovani.sh)
DiscoverableTimeout = 180
PairableTimeout = 180
# mobil, ktery sparovani "zapomnel", se smi sparovat znovu bez potvrzeni
JustWorksRepairing = always

[Policy]
AutoEnable=true
EOF

# BlueZ bere jmeno adapteru z "pretty hostname" (plugin hostname), ne z main.conf
hostnamectl set-hostname --pretty "$BT_NAME" 2>/dev/null || true

mkdir -p /etc/systemd/system/bluealsa.service.d /etc/systemd/system/bluealsa-aplay.service.d
cat > /etc/systemd/system/bluealsa.service.d/bt-audio.conf <<'EOF'
[Service]
ExecStart=
ExecStart=/usr/bin/bluealsa -p a2dp-sink
EOF
cat > /etc/systemd/system/bluealsa-aplay.service.d/bt-audio.conf <<'EOF'
[Service]
ExecStart=
ExecStart=/usr/bin/bluealsa-aplay --profile-a2dp --pcm=audioout
Restart=on-failure
RestartSec=2
EOF

cat > /etc/systemd/system/bt-agent.service <<'EOF'
[Unit]
Description=Bluetooth agent - parovani bez PINu
Requires=bluetooth.service
After=bluetooth.service

[Service]
ExecStart=/usr/bin/bt-agent -c NoInputNoOutput
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

# ---------- spusteni ----------
command -v rfkill >/dev/null && rfkill unblock bluetooth || true
systemctl daemon-reload
systemctl enable mpd.socket mpd.service bluetooth.service bluealsa.service \
  bluealsa-aplay.service bt-agent.service
systemctl stop mpd.service mpd.socket 2>/dev/null || true
systemctl start mpd.socket mpd.service
systemctl restart bluetooth.service
sleep 2
systemctl restart bluealsa.service
sleep 1
systemctl restart bluealsa-aplay.service bt-agent.service
systemctl try-restart bt-audio-daemon.service 2>/dev/null || true
sleep 2

# ---------- vysledek ----------
echo
echo "=== Stav sluzeb ==="
for s in mpd bluetooth bluealsa bluealsa-aplay bt-agent; do
  printf '%-16s %s\n' "$s" "$(systemctl is-active $s.service || true)"
done
echo
echo "=== MPD ==="
ss -ltn | grep -E ':6600\b' || echo "POZOR: port 6600 neposloucha"
mpc outputs || true
mpc lsplaylists || true
echo
echo "=== Bluetooth ==="
if ls /sys/class/bluetooth/hci* >/dev/null 2>&1; then
  bluetoothctl show | grep -E 'Controller|Name|Powered|Discoverable|Pairable' || true
  echo "Kodeky bluealsa:"; bluealsa --help 2>&1 | grep -i -A3 'codecs' || true
else
  echo "VM nevidi zadny Bluetooth adapter - radia funguji, Bluetooth az po predani donglu (qm set <VMID> -usb1 host=VID:PID)."
fi
echo
echo "Test zvuku:   speaker-test -D audioout -c 2 -t sine -l 1"
echo "Test radia:   mpc clear && mpc load 'CRo Radiozurnal' && mpc play"
echo "Parovani:     sudo bash 12-vm-parovani.sh"
echo "IP teto VM:   $(hostname -I)"
