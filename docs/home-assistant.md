# Zapojení do Home Assistantu

Základ (přehrávání rádií) funguje hned po přidání integrací **Music Player Daemon (MPD)** a **Radio Browser**. Tenhle návod přidává zbytek: senzory Bluetooth, párování a ovládání mobilu z HA, automatiku zesilovače a hotový pohled dashboardu.

Soubory jsou ve složce [`ha/`](../ha). Všude si uprav:

| V souborech | Nahraď za |
|---|---|
| `media_player.btaudio` | ID přehrávače, který vytvořila integrace MPD |
| `192.168.1.20` | adresu své VM |
| `switch.zesilovac` | vypínač svého zesilovače (nebo příslušné části vynech) |
| názvy rádií v dashboardu | svoje oblíbené stanice (zdroje přehrávače) |

## Jak spolu VM a HA mluví

- **VM → HA:** služba `bt-audio-daemon` posílá stav jako JSON na webhook v HA – při každé změně a jednou za minutu. Z něj vznikají senzory.
- **HA → VM:** `rest_command` volá API služby na portu 8377. API přijímá jen adresy z `API_ALLOW` a jen pevně dané akce.

## Instalace

### 1. Webhook ID do `secrets.yaml`

`13-vm-daemon-instalace.sh` na konci vypíše řádek, který patří do `/config/secrets.yaml`:

```yaml
btaudio_webhook_id: btaudio-xxxxxxxxxxxxxxxxxxxxxxxx
```

ID je tajné – nedávej ho do repozitáře ani do sdílených konfigurací.

### 2. Senzory – `btaudio-template.yaml`

Zkopíruj soubor do `/config` a v `configuration.yaml` ho přidej pod `template:`:

```yaml
template:
  - !include btaudio-template.yaml
```

Vzniknou entity:

| Entita | Význam |
|---|---|
| `binary_sensor.bt_audio_hraje` | mobil právě přenáší zvuk |
| `binary_sensor.bt_audio_pripojeno` | nějaký mobil je připojený |
| `binary_sensor.bt_audio_parovani` | je otevřené párovací okno |
| `sensor.bt_audio_zarizeni` | jméno připojeného mobilu |
| `sensor.bt_audio_skladba` | název skladby / epizody z mobilu (atributy: interpret, album, stav přehrávače) |
| `sensor.bt_audio_sparovana_zarizeni` | počet spárovaných zařízení (atribut `seznam`) |

### 3. Příkazy – `btaudio-rest_command.yaml`

Obsah vlož pod klíč `rest_command:` v `configuration.yaml`.

| Příkaz | Co udělá |
|---|---|
| `rest_command.btaudio_parovani` | otevře párovací okno (výchozí 3 minuty) |
| `rest_command.btaudio_parovani_stop` | zavře ho dřív |
| `rest_command.btaudio_bt_play` / `_pause` / `_next` / `_previous` | ovládá přehrávač v mobilu (AVRCP) |
| `rest_command.btaudio_bt_odpojit` | odpojí připojený mobil |
| `rest_command.btaudio_bt_odebrat` | zruší spárování mobilu vybraného v `input_select.btaudio_mobil` |

### 4. Výběr mobilu – `btaudio-input_select.yaml`

Vlož do `configuration.yaml`. Seznam možností plní automatizace z kroku 5.

### 5. Automatizace – `btaudio-automations.yaml`

Přidej na konec `automations.yaml`:

- **Zapnout zesilovač při přehrávání** – když začne hrát rádio nebo mobil.
- **Vypnout zesilovač po 5 minutách ticha.**
- **Seznam spárovaných mobilů** – udržuje možnosti výběru z kroku 4.
- **Znovu načíst přehrávač, když je nedostupný** – integrace MPD se po výpadku nebo restartu VM umí zaseknout; když je přehrávač nedostupný déle než 3 minuty, automatizace integraci znovu načte (zkouší to každých 15 minut).

Pozor: automatika o jiných zdrojích zvuku neví. Pokud zesilovač používáš i pro něco dalšího, doplň ten přehrávač do spouštěčů a podmínek obou automatizací, jinak ti ho po 5 minutách vypne.

### 6. Dashboard – `dashboard-radio.yaml`

Dashboard → Upravit → přidat pohled → Upravit v YAML → vložit obsah souboru. Pohled obsahuje vypínač zesilovače, tlačítka rádií, přehrávač s hlasitostí, stav Bluetooth, název skladby, ovládání mobilu, párování, odpojení a odebrání mobilu. Používá jen vestavěné karty.

### 7. Restart

Zkontroluj konfiguraci (Nástroje pro vývojáře → YAML → Zkontrolovat konfiguraci) a restartuj Home Assistant. Senzory se naplní do minuty.

## Zvuk z Home Assistantu do reproduktorů

Přehrávač z VM je běžný `media_player`, takže do něj jde poslat hlášení i zvuk z adresy:

```yaml
action: tts.speak
target:
  entity_id: tts.NAZEV_TTS_ENTITY
data:
  media_player_entity_id: media_player.btaudio
  message: Pračka doprala.
```

```yaml
action: media_player.play_media
target:
  entity_id: media_player.btaudio
data:
  media_content_type: music
  media_content_id: http://adresa/soubor.mp3
```

Přehrání nahradí to, co právě hraje, a rádio se po něm samo nevrátí. Když je zesilovač vypnutý, sepne až se začátkem přehrávání, takže první vteřina může chybět.

## Podcasty (AntennaPod a podobné)

Aplikace v mobilu hraje přes Bluetooth jako cokoli jiného: na dashboardu je vidět název epizody a tlačítka play / pauza / další / předchozí ji ovládají. V aplikaci se vyplatí zapnout pokračování po připojení Bluetooth a nastavit, co mají dělat tlačítka další/předchozí.
