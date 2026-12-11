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

## Pauza živého streamu a zaseknutý přehrávač

Příznak: po restartu VM nebo po delší pauze pustíš rádio, hraje minutu až dvě a ztichne. Přehrávač pak nereaguje na nic – `mpc status` skončí na „Timeout while connecting", v Home Assistantu nejdou tlačítka. Další restart VM nepomůže, po něm se to zopakuje.

Co se děje:

- V `/etc/mpd.conf` je `restore_paused "yes"`, aby rádio po restartu samo nezačalo hrát. Když ale MPD končí ve chvíli, kdy rádio hraje, nový MPD stream otevře, naplní si zásobu a zůstane v pauze. Stejně dopadne pauza z Home Assistantu nebo z MPD klienta.
- V pauze MPD přestane ze spojení číst. Změřeno: zhruba 2 minuty po začátku pauzy je plná zásoba MPD i přijímací fronta jádra (dohromady kolem 1,8 MB, necelé 2 minuty zvuku při 128 kbit/s) a stanice dostane nulové okno. Co s takovým spojením udělá, záleží na ní: při pokusech ho držela i 38 minut a po obnovení čtení posílala dál, v provozu bylo po 36 minutách i po 24 hodinách mrtvé – bez FIN i RST, takže ho VM dál vedla jako otevřené. Na živé spojení se v pauze spolehnout nedá.
- „Play" pak dohraje zásobu a další data už nepřijdou. MPD nemá u streamu žádný limit na čekání, do logu píše `Decoder is too slow` a čeká donekonečna.
- Hlídač zadrhávání v tu chvíli pošle `stop` a `play`, což má navázat nové spojení. V provozu se ale MPD 0.24.4 dvakrát ze dvou případů právě v té chvíli zasekl: `stop` nedoběhl, všechna vlákna čekala na zámek a port 6600 přestal přijímat spojení. `systemctl restart mpd` na takový proces čeká 90 sekund, než ho zabije.
- Kdo v tomhle stavu restartuje VM, nastraží past znovu: soubor stavu říká „hraje", takže MPD po startu skončí zase v pauze se streamem.

Řešení ve službě `bt-audio-daemon`:

- **`PAUSE_TO_STOP`:** jakmile je MPD v pauze, služba pošle `stop`. Platí po startu VM i pro pauzu od uživatele. Fronta zůstane, další „play" naváže čerstvé spojení. Pauza se tím pádem u rádia chová jako zastavení.
- **`HANG_RESTART`:** služba se každých 30 sekund zeptá MPD na stav. Po třech pokusech bez odpovědi (a jen když má služba `mpd` běžet) ho ukončí signálem KILL a spustí znovu; pokud rádio předtím hrálo, pustí ho. Totéž udělá hned, když MPD neodpoví po `stop` od hlídače zadrhávání. Nejvýš jednou za 5 minut.

Ověřeno na běžící VM, bez zvuku: MPD spuštěný se stavem „pauza" služba do 3 sekund zastavila; MPD zmrazený signálem STOP byl za 94 sekund nahrazen novým procesem.

Co se zopakovat podařilo a co ne: mrtvé spojení jde napodobit zahozením příchozích paketů streamu (`tc`, filtr na `ingress`). Druhý MPD pak po „play" dohrál zásobu, zastavil se na stejném místě jako v provozu a psal `Decoder is too slow`. Samotné zaseknutí se ale ve třech pokusech neukázalo – `stop` i následné `play` prošly, i s výstupem ALSA přes dmix, hardwarovým mixerem a dotazy na stav každých 10 sekund. Proč se MPD v provozu zasekl, tedy nevíme; `HANG_RESTART` proto nehledí na příčinu a hlídá jen to, jestli MPD odpovídá.

K ladění se hodí druhý MPD na jiném portu s výstupem `null`, nebo s výstupem ALSA do tiché virtuální karty (`modprobe snd-dummy`) – hraje „do prázdna" a nezapne zesilovač. Stav spojení na stream ukáže `ss -tinp` (položky `lastrcv` a `bytes_received`).

## Zvuk se po šesti dnech běhu rozpadne (chyba QEMU)

Příznak: VM běží několik dní bez potíží a pak najednou rádio i Bluetooth jen chrčí a zadrhávají se, nebo nehrají vůbec. V logu MPD je `Failed to play on … snd_pcm_poll_descriptors() failed: Broken pipe` a každý další pokus skončí `Failed to open audio output`, `bluealsa-aplay` hlásí jeden `ALSA playback PCM underrun` za druhým. Jádro VM ani hostitel nehlásí nic. Restart MPD nepomůže, restart VM ano – na dalších šest dní.

Příčina je chyba v emulaci řadiče xHCI v QEMU. Řadič počítá čas v mikrorámcích po 125 µs a při plánování izochronních přenosů (zvuk) se u čísla větší než 2^32 ztratila horní polovina. To nastane 2^32 × 125 µs = 6 dní, 5 hodin a 8 minut po spuštění řadiče. Od té chvíle QEMU zvuková data nečasuje a posílá je na zvukovku hned, jak přijdou. Opraveno je to v QEMU commitem `bfb82d57` („hw/usb/hcd-xhci: fix interval alignment after MFINDEX passes 2^32"), který je ve verzích 11.0.5 a 11.1.2 a novějších.

U nás to sedělo na minutu: při obou výpadcích šlo o první pokus něco přehrát po překročení této hranice a poslední přehrávání před ní bylo v pořádku. Třídenní nepřetržitý zátěžový test na mladší VM proběhl bez jediné chyby.

Řešení:

- **Trvalé:** aktualizovat Proxmox (`pve-qemu-kvm` 11.1.2 nebo novější, případně 11.0.5 a novější) a VM **vypnout a zapnout** – restart zevnitř nestačí, nový QEMU se použije až pro nově spuštěnou VM. Běžící verzi ukáže `qm status <vmid> --verbose | grep running-qemu`.
- **Do té doby** (`15-vm-usb-reset-instalace.sh`): VM si řadič sama jednou za čtyři dny v noci odpojí a znovu připojí, když zrovna nic nehraje. Trvá to pět sekund a počítadlo se tím vynuluje. Zvukovka i Bluetooth dongle se načtou znovu, hlasitost zůstane.
- **Záchrana při selhání** (`OUTPUT_HEAL`): když MPD zahlásí selhání výstupu, služba restartuje MPD a `bluealsa-aplay`; když to nepomůže a je nainstalovaný skript z předchozího bodu, resetuje řadič a zkusí hrát znovu. Nejvýš jednou za 5 minut. Ověřeno pokusem s uměle zablokovanou zvukovkou.
- **Záznamník** (`14-vm-monitor-instalace.sh`): každou minutu zapíše stav výstupu, skutečnou rychlost odběru vzorků a stáří řadiče v hodinách (`usb=`).
- **Home Assistant**: integrace MPD po výpadku VM někdy zůstane nedostupná, i když VM už běží. Automatizace ji po 3 minutách nedostupnosti znovu načte.

Volumio na stejném hardwaru mělo podle všeho stejný problém – pomáhal mu pravidelný restart VM.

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
