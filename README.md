# RaspberryPiSurveillanceMonitor

Zeigt vier Kamera-Streams eines Reolink NVR als 2x2-Raster auf einem Fernseher an – mit einem Raspberry Pi 5 als Kiosk-System. Optional steuerbar per REST-API (z. B. aus Home Assistant).

- Ein `mpv`-Prozess pro Kachel: Fällt eine Kamera aus, verbindet sich nur diese neu.
- Läuft unter einem eingeschränkten Benutzer in einer eigenen X11-Sitzung ohne Desktop.
- Verwaltung ausschließlich per SSH über einen separaten Admin-Benutzer.
- Debug-Overlay mit FPS, Bitrate und Pi-Auslastung; Fernansicht per VNC über SSH-Tunnel.

## Voraussetzungen

- Raspberry Pi 5 mit **Raspberry Pi OS (64-bit) mit Desktop** (Bookworm oder neuer, LightDM)
- Admin-Benutzer mit `sudo` und SSH-Zugang (im Raspberry Pi Imager einrichten)
- Reolink NVR mit aktiviertem **RTSP** (*Einstellungen → Netzwerk → Erweitert → Servereinstellungen*), am besten mit eigenem Benutzer, der nur Live-Ansicht darf
- Fernseher an **HDMI 0** (Buchse neben dem USB-C-Anschluss)

## Installation

Per SSH als Admin-Benutzer:

```bash
git clone https://github.com/AustrixDev/RaspberryPiSurveillanceMonitor.git
cd RaspberryPiSurveillanceMonitor
sudo bash install.sh
sudo nano /etc/surveillance-monitor.env   # NVR-Adresse, Benutzer, Passwort, Kanäle
sudo reboot
```

`install.sh` richtet ein:

- Benutzer `kiosk` ohne `sudo`, ohne Passwort und ohne SSH-Zugang
- Autologin von `kiosk` in eine Kiosk-Sitzung ohne Desktop oder Terminal
- 1080p-Ausgabe, kein Bildschirmschoner, kein Konsolen-Autologin
- Skripte nach `/usr/local/bin` (gehören root), Konfiguration `/etc/surveillance-monitor.env` (`root:kiosk`, `640`)
- REST-API mit zufälligem Token

Das Skript kann für Updates erneut ausgeführt werden (`git pull && sudo bash install.sh`); die Konfiguration bleibt erhalten. Optionen: `sudo KIOSK_USER=name bash install.sh`, `sudo HDMI_MODE=1280x720@60 bash install.sh` (`none` = Ausgabe nicht ändern).

## Konfiguration

`/etc/surveillance-monitor.env` – alle Werte mit Beschreibung stehen in [config/surveillance-monitor.env.example](config/surveillance-monitor.env.example). Die wichtigsten:

| Variable | Standard | Bedeutung |
|---|---|---|
| `NVR_HOST`, `NVR_USER`, `NVR_PASS` | – | Zugang zum NVR |
| `CHANNELS` | `1 2 3 4` | Kanäle oben-links, oben-rechts, unten-links, unten-rechts |
| `STREAM` | `sub` | `sub` oder `main` |
| `CODEC` | `h264` | Präfix der Reolink-URL (`h264Preview_…` / `h265Preview_…`) |
| `HWDEC` | `no` | `drm` für H.265-Hauptstreams (der Pi 5 dekodiert nur H.265 in Hardware) |
| `ASPECT` | `stretch` | Bilder mit anderem Seitenverhältnis: `stretch`, `fill` (beschnitten), `fit` (Ränder) |
| `SCREEN_W`, `SCREEN_H`, `SCREEN_RATE` | `1920`, `1080`, `60` | Ausgabemodus |
| `DEBUG` | `0` | Debug-Overlay |

Für vier Kacheln die **Substreams** verwenden: Der Pi 5 hat keinen H.264-Hardware-Decoder, vier Hauptstreams sind für die CPU zu viel. Welche Streams, Codecs und Auflösungen der NVR liefert, zeigt `sudo surveillance-probe`.

Änderungen übernehmen: `sudo systemctl restart lightdm`.

## Befehle

| Befehl | Zweck |
|---|---|
| `sudo surveillance-probe [kanal …]` | Streams mit Codec, Auflösung und FPS auflisten |
| `sudo surveillance-debug on\|off` | Debug-Overlay ein-/ausschalten |
| `sudo surveillance-vnc [--control]` | VNC-Server für die Kiosk-Anzeige (nur über SSH-Tunnel) |
| `sudo tail -f /home/kiosk/.cache/surveillance-monitor.log` | Log |

**Fernansicht:** `ssh -L 5900:localhost:5900 <admin>@<pi>`, dort `sudo surveillance-vnc`, dann im VNC-Viewer `localhost:5900` öffnen.

## REST-API

Lauscht auf Port `8080`, Dokumentation unter `http://<pi>:8080/docs`. Alle Endpunkte außer `/api/v1/health` brauchen `Authorization: Bearer <API_TOKEN>` (anzeigen mit `sudo grep API_TOKEN /etc/surveillance-monitor.env`). Zugriff nur aus den Netzen in `API_ALLOW` (Standard: private Netze).

| Methode | Pfad | Zweck |
|---|---|---|
| `GET` | `/api/v1/health` | Lebenszeichen |
| `GET` | `/api/v1/status` | Ansicht, Stream-Werte je Kachel, Systemwerte |
| `GET` | `/api/v1/cameras` | Kanäle mit Namen (`CAMERA_NAMES`) |
| `GET` | `/api/v1/view` | Aktuelle Ansicht |
| `POST` | `/api/v1/view/fullscreen` | Kamera im Vollbild: `{"channel": 1, "duration": 30, "mode": "spotlight", "stream": "main"}` |
| `DELETE` | `/api/v1/view/fullscreen` | Zurück zum Raster |
| `POST` | `/api/v1/streams/{kanal}/reconnect` | Kachel neu verbinden |
| `POST` | `/api/v1/display/restart` | Anzeige neu starten |
| `PUT` | `/api/v1/debug` | Debug-Overlay schalten: `{"enabled": true}` |
| `GET` | `/api/v1/display` | HDMI-Status, Ausgabemodus, Fernseher an/aus (CEC) |
| `POST` | `/api/v1/display/power` | Fernseher per CEC schalten: `{"on": true}` |

Vollbild-Modi: `spotlight` öffnet ein eigenes Fenster (jeder Kanal, Hauptstream möglich, ca. 1–2 s bis zum Bild); `tile` vergrößert die vorhandene Kachel (sofort, nur Kanäle im Raster). Nach `duration` Sekunden geht es zurück zum Raster, `0` = bis `DELETE`. CEC setzt voraus, dass CEC am Fernseher aktiviert ist.

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
     -d '{"channel": 1, "duration": 30}' http://<pi>:8080/api/v1/view/fullscreen
```

> Die API läuft im LAN über HTTP. Port 8080 nicht ins Internet weiterleiten.

## Fehlersuche

| Symptom | Lösung |
|---|---|
| Fernseher bleibt schwarz | `loginctl list-sessions` muss `kiosk` auf `seat0` zeigen; sonst `sudo bash install.sh` erneut ausführen und neu starten |
| Bild per VNC, aber nicht am Fernseher | Eingang am Fernseher prüfen; Auflösung mit `SCREEN_W`/`SCREEN_H` bzw. `HDMI_MODE` senken |
| Kachel bleibt schwarz | Log prüfen, Stream mit `sudo surveillance-probe <kanal>` testen |
| Bild abgeschnitten | Overscan am Fernseher abschalten („Just Scan“, „Original“) |
| Ruckeln, Drops im Overlay | Substreams nutzen; bei `UNTERSPANNUNG` stärkeres Netzteil |

## Deinstallation

```bash
sudo cp /etc/lightdm/lightdm.conf.bak-surveillance /etc/lightdm/lightdm.conf
sudo cp /boot/firmware/cmdline.txt.bak-surveillance /boot/firmware/cmdline.txt
sudo rm -f /usr/share/xsessions/surveillance-kiosk.desktop /etc/ssh/sshd_config.d/50-surveillance-monitor.conf \
  /etc/X11/xorg.conf.d/10-surveillance-monitor.conf /etc/surveillance-monitor.env \
  /usr/local/bin/surveillance-{monitor,session,vnc,probe,debug,api}
sudo rm -rf /usr/local/share/surveillance-monitor /usr/local/lib/surveillance-monitor
sudo deluser --remove-home kiosk
sudo reboot
```
