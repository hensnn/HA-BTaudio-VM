#!/usr/bin/env python3
"""bt-audio-daemon - ridici sluzba BT audio serveru (VM btaudio).

Co dela:
  * sleduje bluealsa: kdyz mobil zacne hrat pres Bluetooth, zastavi radio (MPD)
  * kdyz mobil dohraje / odpoji se, radio po chvili samo obnovi (pokud predtim hralo)
  * kdyz nekdo pusti radio behem hrani z mobilu, posle mobilu pres AVRCP "pauza"
  * stav posila do Home Assistantu (webhook) - z toho jsou v HA senzory
  * male HTTP API pro Home Assistant: parovani, ovladani prehravace v mobilu

Jen standardni knihovna Pythonu; s BlueZ mluvi pres busctl/bluetoothctl,
s MPD pres mpc, s bluealsa pres bluealsa-cli.
Nastaveni: /etc/bt-audio.conf (KEY=VALUE).
"""
import json
import os
import re
import subprocess
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CONF_FILE = "/etc/bt-audio.conf"
USB_RESET = "/usr/local/bin/bt-audio-usb-reset"   # volitelny, viz 15-vm-usb-reset-instalace.sh
CONF = {
    "HA_WEBHOOK_URL": "",          # http://HA:8123/api/webhook/<id>; prazdne = neposilat
    "API_PORT": "8377",
    "API_ALLOW": "127.0.0.1",      # IP adresy, ktere smi volat API (carkami), "*" = kdokoli
    "RESUME_RADIO": "yes",         # po dohrani z mobilu obnovit radio, ktere predtim hralo
    "RESUME_DELAY": "20",          # s ticha z mobilu, nez se radio obnovi
    "RESUME_DELAY_SHORT": "3",     # totez po kratkem zvuku (notifikace)
    "SHORT_PLAY": "10",            # co je "kratky zvuk" (s)
    "PAUSE_PHONE_ON_RADIO": "yes", # pusteni radia behem hrani z mobilu mobil pozastavi
    "PAIR_WINDOW": "180",          # delka parovaciho okna (s)
    "STUTTER_RESTART": "yes",      # kdyz se radio zacne zadrhavat, znovu navazat stream
    "OUTPUT_HEAL": "yes",          # kdyz MPD neotevre zvukovy vystup, restartovat ho
    "PAUSE_TO_STOP": "yes",        # pauzu radia zmenit na zastaveni (zivy stream v pauze odumre)
    "HANG_RESTART": "yes",         # kdyz MPD prestane odpovidat, zabit ho a spustit znovu
}

lock = threading.RLock()
wake = threading.Event()
state = {
    "running": set(),       # bluealsa PCM (a2dp sink), ktera prave prenaseji zvuk
    "bt_started": 0.0,
    "interrupted": False,   # radio hralo a prerusil ho Bluetooth
    "resume_at": 0.0,
    "own_play_until": 0.0,  # do kdy povazovat start MPD za nas vlastni (obnova)
    "pairing_until": 0.0,
    "radio": "stop",
}
resume_timer = None


def log(msg):
    print(msg, flush=True)


def load_conf():
    try:
        with open(CONF_FILE, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                CONF[k.strip()] = v.strip().strip('"').strip("'")
    except FileNotFoundError:
        log(f"{CONF_FILE} neexistuje, pouzivam vychozi nastaveni")


def yes(key):
    return CONF.get(key, "").lower() in ("yes", "true", "1", "on", "ano")


def num(key, default):
    try:
        return float(CONF.get(key, default))
    except ValueError:
        return float(default)


def run(cmd, timeout=10):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.stdout
    except Exception as e:  # noqa: BLE001
        log(f"prikaz {' '.join(cmd)} selhal: {e}")
        return ""


# ---------------------------------------------------------------- BlueZ

def bluez_snapshot():
    """Pripojena zarizeni, jejich AVRCP prehravace a stav adapteru."""
    snap = {"devices": {}, "players": [], "discoverable": False, "paired": {}}
    out = run(["busctl", "--json=short", "call", "org.bluez", "/",
               "org.freedesktop.DBus.ObjectManager", "GetManagedObjects"])
    try:
        objs = json.loads(out)["data"][0]
    except Exception:  # noqa: BLE001
        return snap

    def val(iface, key):
        return (iface.get(key) or {}).get("data")

    for path, ifaces in objs.items():
        ad = ifaces.get("org.bluez.Adapter1")
        if ad:
            snap["discoverable"] = bool(val(ad, "Discoverable"))
        dev = ifaces.get("org.bluez.Device1")
        if dev and val(dev, "Paired") and val(dev, "Address"):
            snap["paired"][val(dev, "Address")] = val(dev, "Alias") or val(dev, "Name") or "?"
        if dev and val(dev, "Connected"):
            snap["devices"][path] = val(dev, "Alias") or val(dev, "Name") or val(dev, "Address")
    for path, ifaces in objs.items():
        pl = ifaces.get("org.bluez.MediaPlayer1")
        if not pl or not any(path.startswith(d + "/") for d in snap["devices"]):
            continue
        track = val(pl, "Track") or {}
        snap["players"].append({
            "path": path,
            "status": val(pl, "Status") or "",
            "title": (track.get("Title") or {}).get("data") or "",
            "artist": (track.get("Artist") or {}).get("data") or "",
            "album": (track.get("Album") or {}).get("data") or "",
        })
    return snap


def avrcp(method):
    """Posle prikaz (Play/Pause/Next/Previous/Stop) prehravaci v mobilu."""
    done = 0
    for pl in bluez_snapshot()["players"]:
        subprocess.run(["busctl", "call", "org.bluez", pl["path"],
                        "org.bluez.MediaPlayer1", method],
                       capture_output=True, timeout=10)
        done += 1
    log(f"AVRCP {method}: {done} prehravac(u)")
    wake.set()
    return done


MAC_RE = re.compile(r"([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5})")


def bt_remove(device):
    """Zrusi sparovani. 'device' je MAC adresa nebo text 'Jmeno (MAC)' ze seznamu."""
    m = MAC_RE.search(device or "")
    mac = m.group(1).upper() if m else ""
    paired = bluez_snapshot()["paired"]
    if mac not in paired:
        log(f"odebrani: '{device}' neni mezi sparovanymi zarizenimi")
        return False
    btctl("remove", mac)
    log(f"sparovani zruseno: {mac} {paired[mac]}")
    wake.set()
    return True


def bt_disconnect():
    for path in bluez_snapshot()["devices"]:
        subprocess.run(["busctl", "call", "org.bluez", path, "org.bluez.Device1", "Disconnect"],
                       capture_output=True, timeout=15)
    wake.set()


# ---------------------------------------------------------------- MPD (radio)

def radio_state():
    out = run(["mpc", "status"])
    if "[playing]" in out:
        return "play"
    if "[paused]" in out:
        return "pause"
    return "stop"


def mpd_alive(timeout=10):
    """Odpovida MPD na prikazy? (False i kdyz vubec nebezi.)"""
    try:
        r = subprocess.run(["mpc", "status"], capture_output=True, text=True, timeout=timeout)
        return r.returncode == 0
    except Exception:  # noqa: BLE001
        return False


hang_lock = threading.Lock()
last_hang_restart = 0.0


def restart_hung_mpd(play):
    """MPD neodpovida (visi) -> zabit a spustit znovu. Nejvys jednou za 5 minut.

    Stava se, kdyz ma MPD otevreny stream, ze ktereho prestala chodit data, a dostane
    'stop': hlavni vlakno ceka na dekoder, ten na data, a prehravac uz neprijme zadny
    prikaz. Bezny 'systemctl restart' by na nej cekal 90 s, proto nejdriv SIGKILL.
    """
    global last_hang_restart
    if not yes("HANG_RESTART"):
        return False
    with hang_lock:
        if time.time() - last_hang_restart < 300:
            return False
        last_hang_restart = time.time()
        log("MPD neodpovida -> zabijim ho a spoustim znovu")
        try:
            subprocess.run(["systemctl", "kill", "-s", "KILL", "mpd.service"],
                           capture_output=True, timeout=20)
            time.sleep(1)
            subprocess.run(["systemctl", "restart", "mpd.service"],
                           capture_output=True, timeout=60)
        except Exception as e:  # noqa: BLE001
            log(f"restart MPD selhal: {e}")
            return False
        time.sleep(3)
        # novy MPD obnovi posledni stav jako pauzu (restore_paused) se starym streamem;
        # 'stop' ho zahodi, 'play' pak otevre cerstve spojeni
        run(["mpc", "-q", "stop"])
        if play:
            with lock:
                state["own_play_until"] = time.time() + 8
            run(["mpc", "-q", "play"])
            time.sleep(4)
        log("po restartu MPD: " + ("odpovida, radio " + radio_state() if mpd_alive()
                                   else "PORAD NEODPOVIDA"))
        last_hang_restart = time.time()
    wake.set()
    return True


def mpd_watchdog_loop():
    """Jednou za 30 s zkusi, jestli MPD odpovida; po trech neuspesich za sebou ho restartuje."""
    fails = 0
    while True:
        time.sleep(30)
        if mpd_alive():
            fails = 0
            continue
        fails += 1
        if fails < 3:
            continue
        fails = 0
        # nezasahovat, kdyz MPD nekdo zastavil schvalne nebo se prave restartuje
        active = run(["systemctl", "is-active", "mpd.service"]).strip()
        if active != "active":
            continue
        with lock:
            was_playing = state["radio"] == "play" and not state["running"]
        restart_hung_mpd(play=was_playing)


def cancel_resume():
    global resume_timer
    with lock:
        if resume_timer:
            resume_timer.cancel()
            resume_timer = None
        state["resume_at"] = 0.0


def schedule_resume(delay):
    global resume_timer
    with lock:
        cancel_resume()
        state["resume_at"] = time.time() + delay
        resume_timer = threading.Timer(delay, resume_radio)
        resume_timer.daemon = True
        resume_timer.start()
    log(f"radio se obnovi za {delay:.0f} s, pokud mobil nezacne znovu hrat")


def resume_radio():
    with lock:
        state["resume_at"] = 0.0
        if state["running"] or not state["interrupted"]:
            return
        state["interrupted"] = False
        state["own_play_until"] = time.time() + 8
    log("obnovuji radio")
    run(["mpc", "-q", "play"])
    wake.set()


def on_bt_start():
    cancel_resume()
    with lock:
        state["bt_started"] = time.time()
    if radio_state() == "play":
        with lock:
            state["interrupted"] = True
        log("mobil zacal hrat -> zastavuji radio")
        run(["mpc", "-q", "stop"])
    else:
        log("mobil zacal hrat")


def on_bt_stop():
    with lock:
        played = time.time() - state["bt_started"]
        interrupted = state["interrupted"]
    log(f"mobil prestal hrat (hral {played:.0f} s)")
    if interrupted and yes("RESUME_RADIO"):
        short = played < num("SHORT_PLAY", 10)
        schedule_resume(num("RESUME_DELAY_SHORT", 3) if short else num("RESUME_DELAY", 20))


def set_running(path, on):
    with lock:
        was = bool(state["running"])
        if on:
            state["running"].add(path)
        else:
            state["running"].discard(path)
        now = bool(state["running"])
    if now and not was:
        on_bt_start()
    elif was and not now:
        on_bt_stop()
    wake.set()


def on_radio_play():
    """MPD zacal hrat. Kdyz to nebyla nase obnova, pustil ho uzivatel."""
    with lock:
        own = time.time() < state["own_play_until"]
        bt_playing = bool(state["running"])
        if not own:
            state["interrupted"] = False
    if own:
        return
    cancel_resume()
    if bt_playing and yes("PAUSE_PHONE_ON_RADIO"):
        log("radio pusteno behem hrani z mobilu -> pozastavuji mobil")
        avrcp("Pause")


def mpd_loop():
    last = None
    while True:
        st = radio_state()
        if st == "pause" and yes("PAUSE_TO_STOP"):
            # Zivy stream se neda pozastavit: MPD prestane cist, stanice spojeni po chvili
            # zahodi a pozdejsi "play" dohraje starou zasobu a zasekne se. Stava se to i
            # po restartu VM (restore_paused vrati hrajici radio jako pauzu).
            log("radio je v pauze -> zastavuji (zivy stream se neda pozastavit)")
            run(["mpc", "-q", "stop"])
            st = radio_state()
        if st != last:
            with lock:
                state["radio"] = st
            if st == "play":
                on_radio_play()
            last = st
            wake.set()
        try:
            r = subprocess.run(["mpc", "idle", "player"], capture_output=True, text=True)
            if r.returncode != 0:
                time.sleep(5)
        except Exception:  # noqa: BLE001
            time.sleep(5)


def restart_stream():
    with lock:
        if state["running"] or state["radio"] != "play":
            return
        state["own_play_until"] = time.time() + 8
    log("radio se zadrhava (dosla zasoba dat) -> znovu navazuji stream")
    run(["mpc", "-q", "stop"])
    if not mpd_alive():
        # stream uplne odumrel a MPD se na 'stop' zasekl
        restart_hung_mpd(play=True)
        return
    run(["mpc", "-q", "play"])
    wake.set()


def heal_output():
    """MPD nedokaze otevrit zvukovy vystup (napr. 'Broken pipe' v dmix po dlouhem hrani).

    Novy proces MPD a bluealsa-aplay si sdileny vystup zalozi znovu; pak zkusit hrat.
    """
    log("zvukovy vystup selhal -> restartuji MPD a bluealsa-aplay")
    subprocess.run(["systemctl", "restart", "bluealsa-aplay.service", "mpd.service"],
                   capture_output=True, timeout=60)
    time.sleep(3)
    with lock:
        state["own_play_until"] = time.time() + 8
    run(["mpc", "-q", "play"])
    time.sleep(4)
    if radio_state() == "play":
        log("po restartu MPD: hraje")
        wake.set()
        return
    log("po restartu MPD: NEHRAJE - vystup je porad nedostupny")
    # Druhy stupen: reset virtualniho USB radice (chyba QEMU < 11.0.5 / 11.1.2 - zhruba
    # 6,2 dne po startu radice prestane casovat zvukova data). Skript je volitelny
    # (15-vm-usb-reset-instalace.sh); bez nej pomuze jen restart VM.
    if os.path.exists(USB_RESET):
        log("zkousim reset USB radice")
        try:
            subprocess.run([USB_RESET, "--force"], capture_output=True, timeout=120)
        except Exception as e:
            log("reset USB radice selhal: %s" % e)
        time.sleep(2)
        with lock:
            state["own_play_until"] = time.time() + 8
        run(["mpc", "-q", "play"])
        time.sleep(4)
        log("po resetu USB radice: " + ("hraje" if radio_state() == "play" else "NEHRAJE - pomuze restart VM"))
    wake.set()


def mpd_log_loop():
    """Hlida log MPD: selhani zvukoveho vystupu a zadrhavani radia.

    Zivy stream ma v MPD jen malou zasobu dat (uvodni davku ze serveru). Kdyz se
    po hodinach vycerpa, MPD zacne kazdych par sekund vkladat ticho ("Decoder is
    too slow; playing silence to avoid xrun") a samo se z toho nedostane - zasobu
    uz nema z ceho obnovit. Nove pripojeni ke streamu prinese novou davku.
    """
    hits = []
    last_restart = 0.0
    last_heal = 0.0
    while True:
        try:
            p = subprocess.Popen(["journalctl", "-u", "mpd", "-f", "-n", "0", "-o", "cat"],
                                 stdout=subprocess.PIPE, text=True, bufsize=1)
            for line in p.stdout:
                # MPD hlasi selhani vystupu ruznymi slovy podle toho, kde k nemu dojde
                if "Failed to open" in line or "Failed to play on" in line:
                    if time.time() - last_heal > 300 and yes("OUTPUT_HEAL"):
                        last_heal = time.time()
                        heal_output()
                        last_heal = time.time()
                    continue
                if "Decoder is too slow" not in line:
                    continue
                now = time.time()
                hits = [t for t in hits if now - t < 15] + [now]
                if len(hits) >= 2 and now - last_restart > 60 and yes("STUTTER_RESTART"):
                    hits = []
                    last_restart = now
                    restart_stream()
            p.wait()
        except Exception as e:  # noqa: BLE001
            log(f"sledovani logu MPD: {e}")
        time.sleep(5)


# ---------------------------------------------------------------- bluealsa

def sync_running():
    with lock:
        state["running"].clear()
    for pcm in run(["bluealsa-cli", "list-pcms"]).split():
        if "/a2dpsnk/" not in pcm:
            continue
        info = run(["bluealsa-cli", "info", pcm])
        if "Running: true" in info:
            set_running(pcm, True)


def bluealsa_loop():
    while True:
        try:
            p = subprocess.Popen(["stdbuf", "-oL", "bluealsa-cli", "monitor", "--properties"],
                                 stdout=subprocess.PIPE, text=True, bufsize=1)
            sync_running()
            for line in p.stdout:
                parts = line.split()
                if not parts:
                    continue
                ev = parts[0]
                if ev == "PropertyChanged" and len(parts) >= 4 and parts[2] == "Running":
                    if "/a2dpsnk/" in parts[1]:
                        set_running(parts[1], parts[3] == "true")
                elif ev == "PCMRemoved" and len(parts) >= 2:
                    set_running(parts[1], False)
                elif ev == "ServiceStopped":
                    for pcm in list(state["running"]):
                        set_running(pcm, False)
                wake.set()
            p.wait()
        except Exception as e:  # noqa: BLE001
            log(f"bluealsa monitor: {e}")
        time.sleep(3)


# ---------------------------------------------------------------- parovani

def btctl(*args):
    return run(["bluetoothctl", *args], timeout=15)


def pair_worker():
    window = num("PAIR_WINDOW", 180)
    log(f"parovaci okno otevreno na {window:.0f} s")
    btctl("power", "on")
    btctl("pairable", "on")
    btctl("discoverable", "on")
    wake.set()
    while True:
        with lock:
            if time.time() >= state["pairing_until"]:
                break
        for line in btctl("devices", "Paired").splitlines():
            parts = line.split()
            if len(parts) >= 2 and parts[0] == "Device":
                if "Trusted: yes" not in btctl("info", parts[1]):
                    btctl("trust", parts[1])
                    log(f"sparovano: {' '.join(parts[1:])}")
        time.sleep(3)
    btctl("discoverable", "off")
    btctl("pairable", "off")
    with lock:
        state["pairing_until"] = 0.0
    log("parovaci okno zavreno")
    wake.set()


def pair_start():
    with lock:
        active = state["pairing_until"] > time.time()
        state["pairing_until"] = time.time() + num("PAIR_WINDOW", 180)
    if not active:
        threading.Thread(target=pair_worker, daemon=True).start()


def pair_stop():
    with lock:
        if state["pairing_until"]:
            state["pairing_until"] = 1.0


# ---------------------------------------------------------------- stav a Home Assistant

def build_status(snap=None):
    snap = snap or bluez_snapshot()
    pl = snap["players"][0] if snap["players"] else {}
    now = time.time()
    with lock:
        return {
            "bt_connected": bool(snap["devices"]),
            "bt_device": ", ".join(sorted(snap["devices"].values())),
            "bt_playing": bool(state["running"]),
            "bt_status": pl.get("status", ""),
            "bt_title": pl.get("title", ""),
            "bt_artist": pl.get("artist", ""),
            "bt_album": pl.get("album", ""),
            "pairing": bool(snap["discoverable"]) or state["pairing_until"] > now,
            "pairing_remaining": max(0, int(state["pairing_until"] - now)),
            "paired": sorted(f"{name} ({mac})" for mac, name in snap["paired"].items()),
            "radio": state["radio"],
            "radio_interrupted": state["interrupted"],
            "resume_in": max(0, int(state["resume_at"] - now)) if state["resume_at"] else 0,
        }


def push_loop():
    last_sent, last_time, last_err = None, 0.0, 0.0
    while True:
        wake.wait(timeout=5)
        wake.clear()
        time.sleep(0.3)  # nechat dobehnout souvisejici zmeny
        st = build_status()
        url = CONF.get("HA_WEBHOOK_URL", "")
        if not url:
            continue
        key = {k: v for k, v in st.items() if k not in ("pairing_remaining", "resume_in")}
        if key == last_sent and time.time() - last_time < 60:
            continue
        try:
            req = urllib.request.Request(url, data=json.dumps(st).encode(),
                                         headers={"Content-Type": "application/json"}, method="POST")
            urllib.request.urlopen(req, timeout=5).read()
            last_sent, last_time = key, time.time()
        except Exception as e:  # noqa: BLE001
            if time.time() - last_err > 300:
                log(f"Home Assistant webhook nedostupny: {e}")
                last_err = time.time()


class Api(BaseHTTPRequestHandler):
    def _send(self, code, body):
        data = json.dumps(body, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _allowed(self):
        allow = [a.strip() for a in CONF.get("API_ALLOW", "").split(",") if a.strip()]
        ip = self.client_address[0].replace("::ffff:", "")
        return "*" in allow or ip in allow

    def do_GET(self):  # noqa: N802
        if not self._allowed():
            return self._send(403, {"error": "forbidden"})
        if self.path.rstrip("/") in ("", "/status"):
            return self._send(200, build_status())
        self._send(404, {"error": "not found"})

    def do_POST(self):  # noqa: N802
        if not self._allowed():
            return self._send(403, {"error": "forbidden"})
        actions = {
            "/pair": pair_start,
            "/pair/stop": pair_stop,
            "/bt/play": lambda: avrcp("Play"),
            "/bt/pause": lambda: avrcp("Pause"),
            "/bt/next": lambda: avrcp("Next"),
            "/bt/previous": lambda: avrcp("Previous"),
            "/bt/disconnect": bt_disconnect,
        }
        path = self.path.rstrip("/")
        body = {}
        try:
            n = int(self.headers.get("Content-Length") or 0)
            if 0 < n < 4096:
                body = json.loads(self.rfile.read(n).decode("utf-8"))
        except Exception:  # noqa: BLE001
            body = {}
        if path == "/bt/remove":
            ok = bt_remove(str(body.get("device") or body.get("mac") or ""))
            return self._send(200 if ok else 404, build_status())
        fn = actions.get(path)
        if not fn:
            return self._send(404, {"error": "not found"})
        fn()
        wake.set()
        self._send(200, build_status())

    def log_message(self, fmt, *args):
        if self.command == "POST":
            log(f"API {self.client_address[0]} {self.command} {self.path}")


def main():
    load_conf()
    log("bt-audio-daemon startuje; webhook " + ("nastaven" if CONF["HA_WEBHOOK_URL"] else "NENASTAVEN"))
    for target in (bluealsa_loop, mpd_loop, mpd_log_loop, mpd_watchdog_loop, push_loop):
        threading.Thread(target=target, daemon=True).start()
    srv = ThreadingHTTPServer(("0.0.0.0", int(num("API_PORT", 8377))), Api)
    srv.serve_forever()


if __name__ == "__main__":
    main()
