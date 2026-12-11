# HA-BTaudio-VM

**Bluetooth reproduktor a internetová rádia z Proxmox serveru, ovládané z Home Assistantu.**

Malá virtuálka (Debian 13), která do obyčejné USB zvukovky zapojené v Proxmox serveru hraje dvě věci: zvuk z mobilu přes Bluetooth a internetová rádia. Home Assistant k ní slouží jako ovladač – vybíráš v něm stanice, vidíš, co hraje z mobilu, páruješ nové telefony a spínáš zesilovač. Vzniklo to jako náhrada Volumia, které na serveru sloužilo jen na rádia a Bluetooth vstup neumělo.

*A small Proxmox VM (Debian 13) that turns a USB sound card into a Bluetooth A2DP speaker and an internet-radio player (MPD), with Home Assistant as the remote: station picker, now-playing info from the phone, pairing, and amplifier power automation. Documentation is in Czech.*

- **Bluetooth z mobilu:** server se v mobilu tváří jako reproduktor. Párování se otevírá na povel, jen na 3 minuty.
- **Internetová rádia:** přehrává MPD, stanice se vybírají v Home Assistantu (integrace MPD + Radio Browser).
- **Chytré přepínání:** když začne hrát mobil, rádio se zastaví; když mobil dohraje, rádio se samo vrátí.
- **Home Assistant:** hotový pohled dashboardu, senzory stavu Bluetooth, název skladby z mobilu, ovládání přehrávače v mobilu, párování a odebrání mobilu, automatické zapínání zesilovače.
- **Bez kompilace:** všechno z balíčků Debianu, řídicí služba je jeden soubor v Pythonu bez závislostí.

## Jak to funguje

```
 mobil ──Bluetooth A2DP──▶ USB BT dongle ─┐          Home Assistant
                                          │           ├ integrace MPD ─────── port 6600
              Proxmox: USB passthrough    │           ├ Radio Browser (katalog rádií)
                                          │           └ webhook ◀── stav │ příkazy ──▶ port 8377
        ┌─────────────────────────────────▼────────────────────────────│──────────┐
        │ VM „btaudio" (Debian 13)                                     │          │
        │                                                              ▼          │
        │  bluetoothd + bt-agent        bt-audio-daemon ◀──────▶ MPD (rádia)      │
        │  bluealsa (A2DP sink)          (přepínání, párování,        │           │
        │  bluealsa-aplay ─────────┐      stav do HA)                 │           │
        │                          ▼                                  ▼           │
        │                    ALSA dmix „audioout" (48 kHz, sdílený výstup)        │
        └──────────────────────────│──────────────────────────────────────────────┘
              Proxmox: USB passthrough
                                   ▼
                          USB zvukovka ──▶ zesilovač
```

| Součást | Role |
|---|---|
| **MPD** | přehrává streamy rádií; ovládá se po síti (Home Assistant, libovolný MPD klient) |
| **BlueZ + bluez-alsa** | přijímá zvuk z mobilu (A2DP) a posílá ho do ALSA |
| **ALSA dmix** | jeden sdílený výstup na 48 kHz pro rádio i Bluetooth |
| **bt-audio-daemon** | hlídá, kdo hraje, přepíná mezi rádiem a mobilem, otevírá párování, posílá stav do HA |

## Co je potřeba

- **Proxmox VE** 8 nebo 9 (testováno na 9.2). Musí to být VM, ne kontejner – viz [poznámky k návrhu](docs/poznamky-k-navrhu.md#proč-vm-a-ne-kontejner).
- **USB zvukovka.**
- **USB Bluetooth dongle, který Linux umí.** Ověřený je Realtek RTL8761BU (`0bda:8771`, např. TP-Link UB500). Levné dongly Barrot (`33fa:0001`) nefungují. Podrobnosti v [poznámkách](docs/poznamky-k-navrhu.md#bluetooth-dongle).
- **Home Assistant** (volitelně) – bez něj fungují rádia přes jakéhokoli MPD klienta a Bluetooth také, jen bez dashboardu.
- Veřejný SSH klíč na počítači, ze kterého budeš VM spravovat.

Nároky VM: 1 jádro, 768 MB RAM, 8 GB disku.

## Instalace

V příkladech je Proxmox `192.168.1.10`, nová VM `192.168.1.20` a Home Assistant `192.168.1.30` – nahraď svými adresami.

### 1. Zkopírovat skripty a klíč na Proxmox

```bash
scp scripts/00-host-diagnostika.sh scripts/10-host-vytvor-vm.sh root@192.168.1.10:/root/
scp ~/.ssh/id_ed25519.pub root@192.168.1.10:/root/btaudio-key.pub
```

### 2. Zjistit ID zvukovky a donglu (na Proxmoxu)

```bash
bash /root/00-host-diagnostika.sh
```

Skript jen čte. Vypíše USB zvukovky (hodnota pro `SOUND_USB`) a Bluetooth adaptéry, které hostitel dokázal inicializovat. Když u Bluetooth vypíše „ŽÁDNÝ" a v `dmesg` jsou chyby, dongle v Linuxu nepojede a je potřeba jiný.

### 3. Vytvořit VM (na Proxmoxu)

```bash
SOUND_USB=08bb:2902 STORAGE=local-lvm bash /root/10-host-vytvor-vm.sh
```

Stáhne Debian 13 (varianta *generic*, s ověřením kontrolního součtu), vytvoří VM 140 a předá jí zvukovku a dongle. VM nespouští. Na konci vypíše **MAC adresu** – zarezervuj jí v routeru pevnou IP ještě před prvním startem. Další volby (`VMID`, `IPCONF`, `BT_USB`, `OLD_VMID`…) jsou popsané v hlavičce skriptu.

Zvukovku smí mít jen jedna běžící VM. Pokud ji teď používá jiná (třeba Volumio), nejdřív ji vypni:

```bash
qm shutdown <stará VM> && qm set <stará VM> --onboot 0
qm start 140 && qm set 140 --onboot 1
```

### 4. Nainstalovat software do VM

```bash
scp scripts/11-vm-instalace.sh scripts/12-vm-parovani.sh scripts/13-vm-daemon-instalace.sh vm/bt-audio-daemon.py btaudio@192.168.1.20:
ssh btaudio@192.168.1.20
sudo BT_NAME="BTaudio" bash 11-vm-instalace.sh
sudo HA_IP=192.168.1.30 bash 13-vm-daemon-instalace.sh
sudo reboot
```

`BT_NAME` je jméno, které uvidí mobil. Druhý skript na konci vypíše řádek `btaudio_webhook_id: …` pro `secrets.yaml` v Home Assistantu. Restart je potřeba kvůli firmwaru donglu a případné aktualizaci jádra.

Test po restartu (ve VM):

```bash
speaker-test -D audioout -c 2 -t sine -l 1      # pípnutí do reproduktorů
mpc clear && mpc load 'CRo Radiozurnal' && mpc play   # rádio
sudo bash 12-vm-parovani.sh                     # 3 minuty na spárování mobilu
```

### 5. Home Assistant

Přidej integrace **Music Player Daemon (MPD)** (hostitel = IP VM, port 6600, bez hesla) a **Radio Browser**. Tím už jde rádia pouštět z Média → Radio Browser.

Dashboard, senzory Bluetooth, párování z HA a automatika zesilovače: [docs/home-assistant.md](docs/home-assistant.md).

## Jak se to chová

| Situace | Co se stane |
|---|---|
| Hraje rádio, mobil začne hrát přes Bluetooth | rádio se hned zastaví, hraje mobil |
| Mobil pozastavíš nebo dohraje | po 20 s ticha se rádio samo obnoví (jen pokud předtím hrálo) |
| Krátký zvuk z mobilu (notifikace, do 10 s) | rádio se přeruší a obnoví už po 3 s |
| Na mobilu vypneš Bluetooth / odejdeš z dosahu | bere se jako konec hraní, rádio se obnoví stejně |
| Mobil se vrátí do dosahu | připojí se sám; rádio přeruší, až začne hrát |
| Hraje mobil, pustíš rádio | mobil dostane povel „pauza" (AVRCP) a hraje rádio |
| Hrálo jen z mobilu | po skončení je ticho |
| Rádio zastavíš ručně | zůstane zastavené |
| Rádio pozastavíš (pauza) | zastaví se – živý stream pozastavit nejde; další puštění naváže čerstvé spojení |
| Restart VM | rádio samo nezačne (i když před restartem hrálo); mobil se připojí, až na něm pustíš zvuk |

**Hlasitost** v MPD (a tedy v Home Assistantu) ovládá přímo regulátor zvukovky a platí pro rádio i Bluetooth. Tlačítka na mobilu k tomu ztlumují jen zvuk z mobilu.

**Poměr rádio / mobil.** Rádia bývají výrazně hlasitější než zvuk z mobilu a regulátor zvukovky má malý rozsah (u testované karty 28 dB). Když je mobil proti rádiu potichu, zeslab rádio: spusť instalaci s `RADIO_GAIN_DB`, např. `sudo RADIO_GAIN_DB=-20 bash 11-vm-instalace.sh`, nebo ve VM uprav násobitel `ttable` u `pcm.radioout` v `/etc/asound.conf` (0.316 = −10 dB, 0.100 = −20 dB) a pusť `sudo systemctl restart mpd`.

**Latence Bluetooth** je kolem půl sekundy – na hudbu a podcasty bez problému, u videa je vidět.

## Nastavení

Řídicí služba čte `/etc/bt-audio.conf`. Po změně `sudo systemctl restart bt-audio-daemon`.

| Volba | Výchozí | Význam |
|---|---|---|
| `HA_WEBHOOK_URL` | – | kam posílat stav; prázdné = neposílat |
| `API_PORT` | `8377` | port API pro Home Assistant |
| `API_ALLOW` | `127.0.0.1,<IP HA>` | adresy, které smí API volat |
| `RESUME_RADIO` | `yes` | po dohrání z mobilu obnovit rádio |
| `RESUME_DELAY` | `20` | za kolik sekund ticha |
| `RESUME_DELAY_SHORT` | `3` | totéž po krátkém zvuku |
| `SHORT_PLAY` | `10` | co je „krátký zvuk" (s) |
| `PAUSE_PHONE_ON_RADIO` | `yes` | puštění rádia pozastaví mobil |
| `PAIR_WINDOW` | `180` | délka párovacího okna (s) |
| `STUTTER_RESTART` | `yes` | když se rádio začne zadrhávat, znovu navázat stream |
| `OUTPUT_HEAL` | `yes` | když přehrávač neotevře zvukový výstup, restartovat ho a zkusit hrát znovu; když to nepomůže, resetovat USB řadič (je-li nainstalovaný skript 15) |
| `PAUSE_TO_STOP` | `yes` | pauzu rádia změnit na zastavení (stream v pauze odumře a po obnovení by se přehrávač zasekl) |
| `HANG_RESTART` | `yes` | když přehrávač přestane odpovídat na příkazy, ukončit ho a spustit znovu |
| `USB_RESET_DAYS` | `4` | jen se skriptem 15: po kolika dnech v noci resetovat virtuální USB řadič (0 = vypnuto) |

### Přidání rádia

- **Jednorázově:** v HA Média → Radio Browser → stanice → přehrávač z VM.
- **Oblíbená stanice** (objeví se jako zdroj přehrávače): soubor s adresou streamu, název souboru je název stanice.

  ```bash
  echo 'https://adresa.streamu/stanice.mp3' | sudo tee '/var/lib/mpd/playlists/Moje radio.m3u'
  ```

Tři stanice, které zakládá instalační skript, jsou jen ukázka – uprav si je v `11-vm-instalace.sh` nebo je ve VM smaž.

### Správa mobilů

| Úkon | Jak |
|---|---|
| Spárovat mobil | `sudo bash 12-vm-parovani.sh`, nebo dlaždice v HA |
| Vypsat spárované | `bluetoothctl devices Paired` |
| Odebrat mobil | `bluetoothctl remove <MAC>`, nebo tlačítko v HA |

## Řešení potíží

| Příznak | Kam se podívat |
|---|---|
| Něco nehraje, nepřepíná | `sudo journalctl -u bt-audio-daemon -n 50` |
| Mobil se připojí, ale je ticho | `sudo journalctl -u bluealsa-aplay -n 30` |
| Dongle není vidět (`ls /sys/class/bluetooth` je prázdné) | `sudo dmesg \| grep -i -E 'bluetooth\|rtl'` – chybí firmware nebo dongle Linux neumí |
| Zvukovka není vidět | `cat /proc/asound/cards`; drží ji jiná běžící VM? |
| HA se k přehrávači nepřipojí | `ss -ltn \| grep 6600` ve VM |
| Rádio se po hodinách začne zadrhávat | hlídá to služba sama (`STUTTER_RESTART`); v logu je „radio se zadrhava", viz [poznámky](docs/poznamky-k-navrhu.md#zadrhávání-rádia-po-hodinách-hraní) |
| Po zhruba šesti dnech běhu rádio i Bluetooth chrčí nebo nehrají, v logu MPD je „Failed to open/play", pomůže restart VM | chyba QEMU starších než 11.0.5 / 11.1.2: aktualizuj Proxmox a VM vypni a zapni, nebo nainstaluj `15-vm-usb-reset-instalace.sh`; viz [poznámky](docs/poznamky-k-navrhu.md#zvuk-se-po-šesti-dnech-běhu-rozpadne-chyba-qemu) |
| Rádio nehraje z jiného důvodu, v logu MPD je „Failed to open/play" | služba přehrávač sama restartuje (`OUTPUT_HEAL`); historie stavu je v `/var/log/bt-audio-monitor.log` (viz `14-vm-monitor-instalace.sh`) |
| Po restartu VM nebo po delší pauze rádio hraje minutu dvě a pak ztichne, přehrávač nereaguje (`mpc status` skončí chybou) | stream odumřel v pauze a přehrávač se zasekl; služba tomu předchází (`PAUSE_TO_STOP`) a zaseknutý přehrávač sama restartuje (`HANG_RESTART`), v logu je „MPD neodpovida"; viz [poznámky](docs/poznamky-k-navrhu.md#pauza-živého-streamu-a-zaseknutý-přehrávač) |
| Přehrávač je v HA nedostupný, i když VM běží | znovu načíst integraci MPD; automatizace z `ha/btaudio-automations.yaml` to dělá sama |
| Mobil je proti rádiu potichu, rádio nejde dost ztlumit | zeslabit rádio přes `RADIO_GAIN_DB`, viz [Jak se to chová](#jak-se-to-chová) |
| Šum, nekvalitní zvuk | [poznámky k návrhu – zvuk](docs/poznamky-k-navrhu.md#kvalita-zvuku) |
| Stav služby | `curl -s http://127.0.0.1:8377/status` ve VM |

## Bezpečnost

- **MPD (port 6600) je v místní síti bez hesla.** Kdokoli v LAN může ovládat přehrávání. Heslo jde doplnit do `/etc/mpd.conf` a do integrace v HA.
- **Párování je bez PINu**, ale zařízení je viditelné a párovatelné jen během tříminutového okna, které otevřeš ty.
- **API služby (port 8377)** přijímá příkazy jen z adres v `API_ALLOW` a umí jen pevně dané akce (párování, play/pauza, odpojení, odebrání spárovaného zařízení).
- **Webhook ID je tajné.** Patří do `secrets.yaml` v HA a do `/etc/bt-audio.conf` ve VM, ne do repozitáře. Webhook je navíc omezený na místní síť.
- VM nemá firewall; počítá se s důvěryhodnou domácí sítí.

## Stav a známá omezení

Postaveno a provozováno na jedné instalaci (Proxmox VE 9.2, Debian 13, bluez-alsa 4.3, Home Assistant 2026.11, Android). Ověřené v provozu: rádia, Bluetooth přehrávání, zastavení rádia při hraní z mobilu, párování z HA, ovládání přehrávače v mobilu z HA.

Naprogramované, ale při psaní této dokumentace ještě neověřené v reálném provozu:

- automatický návrat rádia po dohrání z mobilu,
- pozastavení mobilu při puštění rádia,
- odebrání spárovaného mobilu tlačítkem v HA (ověřeno jen odmítnutí neznámého zařízení).

Další omezení: kodeky SBC, aptX, aptX-HD (AAC a LDAC balíček v Debianu nemá); když během hraní z mobilu pustíš rádio a mobil povel „pauza" neposlechne, hrají oba zdroje přes sebe.

## Obsah repozitáře

| Soubor | Kde běží | Co dělá |
|---|---|---|
| `scripts/00-host-diagnostika.sh` | Proxmox | jen čte: USB zařízení, Bluetooth adaptéry, úložiště |
| `scripts/10-host-vytvor-vm.sh` | Proxmox | stáhne Debian 13 a vytvoří VM |
| `scripts/11-vm-instalace.sh` | VM | ALSA, MPD, BlueZ, bluez-alsa |
| `scripts/12-vm-parovani.sh` | VM | párovací okno z příkazové řádky |
| `scripts/13-vm-daemon-instalace.sh` | VM | nainstaluje řídicí službu |
| `scripts/14-vm-monitor-instalace.sh` | VM | volitelný záznamník stavu zvukové cesty (diagnostika) |
| `scripts/15-vm-usb-reset-instalace.sh` | VM | pravidelný reset virtuálního USB řadiče; potřeba jen na QEMU starším než 11.0.5 / 11.1.2 |
| `vm/bt-audio-daemon.py` | VM | řídicí služba |
| `ha/packages/btaudio.yaml` | Home Assistant | balíček: senzory Bluetooth, příkazy pro VM, výběr mobilu |
| `ha/btaudio-automations.yaml` | Home Assistant | automatizace zesilovače, seznamu mobilů a přehrávače |
| `ha/dashboard-radio.yaml` | Home Assistant | pohled dashboardu |
| `docs/home-assistant.md` | – | zapojení do Home Assistantu |
| `docs/poznamky-k-navrhu.md` | – | proč je to udělané takhle, na co jsme narazili |
| `LICENSE` | – | licence MIT |

Skripty mají linuxové konce řádků (LF) a `.gitattributes` je tak drží i na Windows.

## Licence

[MIT](LICENSE) – používej, upravuj a šiř volně; bez záruky.
