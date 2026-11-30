# Poznámky k návrhu

Proč je to udělané takhle a na co jsme při stavbě narazili. Hodí se, pokud budeš projekt upravovat nebo stavět na jiném hardwaru.

## Výchozí situace

USB zvukovka byla předaná do virtuálky s Volumiem, které sloužilo jen na internetová rádia. Cílem bylo přidat Bluetooth vstup z mobilu.

Zvažované cesty:

| Varianta | Proč ne / proč ano |
|---|---|
| Doinstalovat Bluetooth do Volumia | Volumio 3 stojí na Debianu 10 po konci podpory; bluez-alsa tam není jako balíček a aktuální verze vyžaduje novější BlueZ, takže by se překládala stará verze ze zdrojáků uvnitř uzavřeného systému. Bluetooth vstup má Volumio jen v placené verzi. |
| Samostatná VM se streamem do Volumia | latence 1–3 s, hodně pohyblivých částí |
| Kontejner (LXC) | Bluetooth v něm nefunguje, viz níže |
| Bluetooth na hostiteli Proxmoxu | zvukovku drží VM, zvuk by se musel posílat po síti; audio stack na hypervizoru |
| **Nová VM místo Volumia** | zvoleno: moderní Debian, vše z balíčků, rádia přes MPD a Home Assistant |

## Proč VM, a ne kontejner

Linuxové jádro povoluje Bluetooth sockety jen v hlavním síťovém jmenném prostoru. V LXC kontejneru proto `bluetoothd` skončí na „Address family not supported by protocol", i když je dongle do kontejneru předaný. Obejít se to dá jen sdílením síťového prostoru s hostitelem, což popírá smysl kontejneru.

## Obraz Debianu: *generic*, ne *genericcloud*

Debian vydává dva cloudové obrazy. *genericcloud* má ořezané jádro bez ovladačů zvuku a Bluetooth. Skript proto stahuje *generic* s plným jádrem.

## Bluetooth dongle

| Dongle | Výsledek |
|---|---|
| Realtek RTL8761BU, `0bda:8771` (např. TP-Link UB500, ASUS USB-BT500) | funguje; potřebuje firmware `rtl_bt/rtl8761bu_fw.bin` z balíčku `firmware-realtek` (komponenta `non-free-firmware`), instalační skript ho doplní |
| Barrot „USB2.0-BT", `33fa:0001` | nefunguje: `Bluetooth: hci0: Opcode 0x0c03 failed: -110` – dongle neodpoví na úvodní reset, adaptér `hci0` vůbec nevznikne (jádro 7.0) |
| CSR8510, `0a12:0001` (např. TP-Link UB400) | nezkoušeno; obecně funguje bez firmwaru, ale pod stejným ID se prodávají i nefunkční klony |

Rychlý test před stavbou: zapojit dongle do Proxmoxu a pustit `00-host-diagnostika.sh`. Když hostitel adaptér inicializuje, ve VM pojede také.

Dongle je nastavený jen na klasický Bluetooth (`ControllerMode = bredr`), aby nepřekážel BLE zařízením, například ESP32 Bluetooth proxy pro Home Assistant.

Vyplatí se krátký USB 2.0 prodlužovací kabel: USB 3.0 porty ruší pásmo 2,4 GHz a dongle nalepený na skříni má horší dosah.

## Kvalita zvuku

Testovací zvukovka je levná C-Media („USB PnP Sound Device"), která se hlásí cizím ID `08bb:2902` a při špatném nastavení šumí. Funkční nastavení jsme převzali z Volumia, kde hrála čistě:

| Nastavení | Hodnota | Kde |
|---|---|---|
| Vzorkovací frekvence karty | vždy 48 kHz | `/etc/asound.conf`, dmix `rate 48000` |
| Převzorkování rádia | soxr, kvalita „high" | `resampler` v `/etc/mpd.conf` |
| Převzorkování Bluetooth (44,1 → 48 kHz) | `speexrate_best` | `rate_converter` v `/etc/asound.conf`, balíček `libasound2-plugins` |
| Hlasitost | hardwarová, regulátor `Speaker` | `mixer_type "hardware"` v `/etc/mpd.conf` |
| Výchozí úroveň regulátoru | 83 ze 151 (−12,8 dB) | nastaví instalace při prvním spuštění |
| Normalizace hlasitosti | zapnutá | `volume_normalization` v `/etc/mpd.conf` |
| Odposlech mikrofonu do výstupu | vypnutý | `Mic Playback Switch` |

První pokus běžel na 44,1 kHz se softwarovou hlasitostí a s regulátorem `Speaker` naplno – pro tuhle kartu nejhorší kombinace. Bez balíčku `libasound2-plugins` by ALSA převzorkovávala Bluetooth nekvalitním lineárním převodníkem.

U jiné zvukovky se regulátor může jmenovat jinak (`PCM`, `Master`…); název je v `/etc/mpd.conf` jako `mixer_control`.

### Rádio je hlasitější než mobil

Hardwarový regulátor je společný pro rádio i Bluetooth a u téhle karty má rozsah jen 28 dB. V provozu vyšlo, že mobil potřebuje zhruba o 20 dB víc než rádio: po přidání na zesilovači kvůli mobilu hrálo rádio příliš nahlas i na 5 %. Proto MPD nehraje přímo do sdíleného výstupu, ale přes `pcm.radioout` – ALSA `plug` s tabulkou `ttable`, která rádio před smícháním vynásobí pevným číslem (`RADIO_GAIN_DB` při instalaci). Bluetooth jde dál přes `audioout` bez zeslabení. Ověřeno měřením do souboru: násobitel 0.1 dá přesně −20 dB.

## Sdílený výstup a přepínání

Zvukovku může v ALSA otevřít jen jeden program. Proto je nad ní `dmix`, do kterého hrají MPD i `bluealsa-aplay` zároveň. Bez další logiky by se rádio a mobil prostě smíchaly, takže přepínání řeší `bt-audio-daemon`:

- sleduje `bluealsa-cli monitor --properties` a reaguje na vlastnost `Running` u A2DP přenosu,
- sleduje `mpc idle player`, aby věděl, kdy rádio pustil uživatel,
- mobil ovládá přes AVRCP (`org.bluez.MediaPlayer1` přes `busctl`), stejnou cestou čte název skladby.

Rádio se při přerušení zastavuje (`stop`), ne pozastavuje: u živého streamu by pauza po čase skončila chybou nebo přehrála zastaralý obsah.

## Zadrhávání rádia po hodinách hraní

Příznak: rádio hraje několik hodin čistě, pak začne zhruba každých 5 sekund krátce vypadávat a nepřestane, dokud ho nepustíš znovu. V logu MPD se opakuje `alsa_output: Decoder is too slow; playing silence to avoid xrun`.

Co se děje: u živého streamu má MPD jen malou zásobu dat – úvodní dávku, kterou server pošle při připojení (jednotky až nízké desítky sekund). Data pak přicházejí stejnou rychlostí, jakou se přehrávají, takže zásoba už nikdy nenaroste. Jakmile se vyčerpá, MPD při každém výpadku vloží kousek ticha a jede dál s nulovou rezervou. Starší MPD (a s ním Volumio) mělo volbu `buffer_before_play`, která rezervu obnovovala; MPD 0.21 a novější ji nemá.

Co zásobu vyčerpá, se nám nepodařilo jednoznačně určit. Měřením jsme vyloučili zvukovku (odebírá vzorky s odchylkou 14 ppm), síť VM i přepínání kvůli Bluetooth. Zbývá drobný rozdíl hodin mezi vysílačem streamu a přehrávačem a krátké výpadky na cestě ke streamu.

Řešení: `bt-audio-daemon` sleduje log MPD. Po dvou hláškách během 15 sekund stream zastaví a pustí znovu (nejvýš jednou za minutu), čímž přijde nová úvodní dávka. Místo hodin zadrhávání je z toho jedno krátké přerušení. Vypíná se volbou `STUTTER_RESTART=no`.

Ověřeno pokusem: při umělém omezení příchozích dat streamu na 48 kbit/s hlídač zasáhl 6 sekund po prvním výpadku.

## Selhání zvukového výstupu po dlouhém běhu

Jednou se po několika dnech běhu stalo, že rádio jen chrčelo a pak nehrálo nic, ani Bluetooth. V logu MPD bylo `Failed to play on … snd_pcm_poll_descriptors() failed: Broken pipe` a každý další pokus skončil `Failed to open audio output`. Pomohl až restart VM. Příčinu se nepodařilo najít: jádro VM ani hostitel v tu chvíli nic nehlásily a při pozdější kontrole přes `usbmon` na hostiteli odcházela na zvukovku bezchybná data (1000 paketů za sekundu po 192 bajtech).

Co je proti tomu nasazené:

- **Samooprava ve službě** (`OUTPUT_HEAL`): když MPD zahlásí selhání výstupu, služba restartuje MPD a `bluealsa-aplay` (nové procesy si sdílený výstup založí znovu) a zkusí hrát. Nejvýš jednou za 5 minut. Ověřeno pokusem s uměle obsazenou zvukovkou; proti skutečné závadě zatím ne.
- **Záznamník** (`14-vm-monitor-instalace.sh`): každou minutu zapíše stav výstupu a skutečnou rychlost odběru vzorků. Při příští závadě bude vidět, kdy a jak začala.
- **Home Assistant**: integrace MPD po výpadku VM někdy zůstane nedostupná, i když VM už běží. Automatizace ji po 3 minutách nedostupnosti znovu načte.

Užitečná kontrola na hostiteli, když zvuk zlobí: `modprobe usbmon` a `cat /sys/kernel/debug/usb/usbmon/<sběrnice>u` – izochronní pakety na zvukovku mají mít stav 0 a délku 192 bajtů (48 kHz, stereo, 16 bitů).

## Drobnosti, které stály čas

- **MPD v Debianu poslouchá jen na localhostu.** Startuje přes systemd socket a `bind_to_address` v `mpd.conf` se při tom ignoruje. Port do sítě se otevírá drop-inem pro `mpd.socket`.
- **Jméno Bluetooth zařízení** bere BlueZ z „pretty hostname" (plugin `hostname`), ne z `main.conf`. Nastavuje se přes `hostnamectl set-hostname --pretty`.
- **Tlačítka Proxmox integrace v HA** (start, vypnutí VM) se vytvářejí zakázaná a je potřeba je povolit ručně.
- **SSH klíč zkopírovaný z Windows** má konce řádků CRLF; skript je před předáním do cloud-init odstraní.
- **Konce řádků ve skriptech** musí být LF, jinak na Linuxu spadnou hned na prvním řádku.

## Co by šlo dodělat

- Skript „hlášení" pro Home Assistant, který před přehráním zapne zesilovač a po něm vrátí rádio.
- Podcasty přímo ze serveru: z exportu odběrů (OPML) denně generovat playlisty s posledními epizodami. Pozice přehrávání z mobilu se tím ale nepřenáší.
- Heslo pro MPD a firewall ve VM pro méně důvěryhodné sítě.
- AAC kodek (vyžadoval by vlastní sestavení bluez-alsa s `libfdk-aac`).

## Zdroje

- bluez-alsa: https://github.com/arkq/bluez-alsa
- `bluealsa-cli monitor`: https://github.com/arkq/bluez-alsa/blob/v4.3.1/doc/bluealsa-cli.1.rst
- Home Assistant – integrace MPD: https://www.home-assistant.io/integrations/mpd/
- Debian cloud images: https://cloud.debian.org/images/cloud/trixie/latest/
- Bluetooth v LXC na Proxmoxu: https://forum.proxmox.com/threads/bluetooth-dongle-not-working-with-lxc.81436/
