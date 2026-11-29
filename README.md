# RaspberryPiSurveillanceMonitor

Zeigt vier Kamera-Streams eines Reolink NVR (RLN8-410E) als 2x2-Raster auf einem 1080p-Fernseher an – mit einem Raspberry Pi 5 und Raspberry Pi OS Desktop.

- Pro Kamera ein eigener `mpv`-Prozess als randloses Fenster auf einem Viertel des Bildschirms. Fällt eine Kamera aus, startet nur dieser Prozess neu (alle 5 s); die anderen Kacheln laufen weiter.
- Streams per RTSP über TCP, standardmäßig **Substreams** (der Pi 5 hat keinen H.264-Hardware-Decoder; Substreams kosten kaum CPU).
- Die Anzeige läuft unter dem eingeschränkten Benutzer **`kiosk`** in einer eigenen X11-Sitzung ohne Desktop. Eingerichtet und verwaltet wird der Pi ausschließlich **per SSH über einen separaten Admin-Benutzer**.

## Inhalt
1. [Überblick: Benutzer und Rechte](#1-überblick-benutzer-und-rechte)
2. [NVR vorbereiten](#2-nvr-vorbereiten)
3. [Raspberry Pi OS installieren](#3-raspberry-pi-os-installieren)
4. [Per SSH anmelden und System aktualisieren](#4-per-ssh-anmelden-und-system-aktualisieren)
5. [Installation mit install.sh](#5-installation-mit-installsh)
6. [Kamerazugang konfigurieren](#6-kamerazugang-konfigurieren)
7. [Fernseher einrichten](#7-fernseher-einrichten)
8. [Neustart und Prüfung](#8-neustart-und-prüfung)
9. [Betrieb und Wartung](#9-betrieb-und-wartung)
10. [Manuelle Einrichtung (was install.sh tut)](#10-manuelle-einrichtung-was-installsh-tut)
11. [Rückgängig machen](#11-rückgängig-machen)

---

## 1. Überblick: Benutzer und Rechte

| Benutzer | Zweck | Rechte |
|---|---|---|
| Admin (z. B. `admin`) | Einrichtung und Wartung per SSH | `sudo`, SSH-Anmeldung (am besten nur per Schlüssel) |
| `kiosk` | zeigt die Kamerabilder am Fernseher | kein `sudo`, Passwort gesperrt, SSH verboten, nur Gruppen `video` und `render` |

| Maßnahme | Wirkung |
|---|---|
| `kiosk` nicht in `sudo`/`adm`, Passwort gesperrt (`passwd -l`) | keine Admin-Rechte, keine Passwort-Anmeldung; nur Autologin am Bildschirm |
| `DenyUsers kiosk` in sshd | keine SSH-Anmeldung als `kiosk` |
| Eigene Kiosk-Sitzung ohne Desktop, Fenstermanager oder Terminal | wer Tastatur/Maus ansteckt, bekommt keine Shell |
| Skripte in `/usr/local/bin` gehören root, Konfiguration `/etc/surveillance-monitor.env` ist `root:kiosk 640` | `kiosk` kann Programm und Konfiguration lesen, aber nicht ändern |
| Home-Verzeichnis von `kiosk` mit `700` | andere Benutzer sehen keine Logs |
| Am NVR eigener Benutzer nur mit Live-Ansicht | ausgelesene Zugangsdaten erlauben keine Änderungen am NVR |

## 2. NVR vorbereiten

In der Reolink-App, im Client oder in der Weboberfläche des RLN8-410E:

1. **RTSP aktivieren:** *Einstellungen → Netzwerk → Erweitert → Servereinstellungen → RTSP* einschalten, Port `554`.
2. **Eigenen Benutzer anlegen:** *Einstellungen → System → Benutzerverwaltung → Benutzer hinzufügen*, Typ **Gast/Benutzer** (nur Live-Ansicht). Ein Passwort aus Buchstaben und Ziffern vermeidet Probleme in der RTSP-URL.
3. **Kanäle notieren:** Die Kameras an den PoE-Ports 1–4 sind die Kanäle `1 2 3 4`.
4. **Feste IP für den NVR:** im Router eine DHCP-Reservierung anlegen oder am NVR eine statische IP setzen.

## 3. Raspberry Pi OS installieren

Mit dem **Raspberry Pi Imager** auf einem anderen Rechner:

1. Gerät *Raspberry Pi 5*, Betriebssystem **Raspberry Pi OS (64-bit)** mit Desktop (nicht *Lite* – benötigt wird LightDM und Xorg).
2. Unter *Einstellungen bearbeiten* (OS-Anpassung):
   - Hostname, z. B. `cammonitor`
   - **Admin-Benutzer** mit Namen und sicherem Passwort anlegen, z. B. `admin` – **nicht** `kiosk`
   - WLAN (falls nicht per Kabel), Zeitzone `Europe/Berlin`, Tastatur `de`
   - Reiter *Dienste*: **SSH aktivieren**, am besten *Nur Authentifizierung per Public Key* mit deinem SSH-Schlüssel
3. Auf die SD-Karte/SSD schreiben, in den Pi stecken, den Pi per **HDMI 0** (die micro-HDMI-Buchse neben dem USB-C-Stromanschluss) mit dem Fernseher und per Netzwerkkabel mit dem Netz verbinden und einschalten.
4. Im Router dem Pi eine feste IP zuweisen (DHCP-Reservierung).

## 4. Per SSH anmelden und System aktualisieren

Vom eigenen Rechner aus:

```bash
ssh admin@cammonitor.local          # oder ssh admin@<IP des Pi>
sudo apt update && sudo apt full-upgrade -y
sudo apt install -y git
sudo reboot
```

Alle weiteren Schritte laufen ebenfalls per SSH als Admin-Benutzer.

## 5. Installation mit install.sh

```bash
ssh admin@cammonitor.local
git clone <repo-url> ~/RaspberryPiSurveillanceMonitor
cd ~/RaspberryPiSurveillanceMonitor
sudo ./install.sh
```

Optionen (vor `./install.sh` angeben, z. B. `sudo HDMI_MODE=3840x2160@30 ./install.sh`):

| Variable | Standard | Bedeutung |
|---|---|---|
| `KIOSK_USER` | `kiosk` | Name des eingeschränkten Benutzers |
| `HDMI_MODE` | `1920x1080@60` | HDMI-Modus für den Fernseher, `none` = nicht ändern |

`install.sh` ist idempotent und kann für Updates erneut ausgeführt werden; die Konfiguration bleibt erhalten. Die einzelnen Schritte stehen in [Abschnitt 10](#10-manuelle-einrichtung-was-installsh-tut).

## 6. Kamerazugang konfigurieren

```bash
sudo nano /etc/surveillance-monitor.env
```

| Variable | Standard | Bedeutung |
|---|---|---|
| `NVR_HOST` | – | IP des NVR |
| `NVR_USER`, `NVR_PASS` | – | NVR-Benutzer aus Schritt 2 (Werte in `'einfache Anführungszeichen'`) |
| `CHANNELS` | `1 2 3 4` | Kanäle in der Reihenfolge oben-links, oben-rechts, unten-links, unten-rechts |
| `STREAM` | `sub` | `sub` (empfohlen) oder `main` |
| `CODEC` | `h264` | Präfix der Reolink-URL (`h264Preview_…` / `h265Preview_…`) |
| `ASPECT` | `stretch` | Bilder mit anderem Seitenverhältnis (z. B. 4:3): `stretch` auf Kachel ziehen, `fill` beschneiden, `fit` mit schwarzen Rändern |
| `HWDEC` | `no` | Hardware-Dekodierung: `no` für H.264 (Pi 5 hat dafür keinen Decoder), `drm` für H.265-Hauptstreams |
| `DEBUG` | `0` | `1` = Debug-Overlay (siehe [Debug-Modus](#debug-modus)); einfacher per `sudo surveillance-debug on` / `off` |
| `SCREEN_W`, `SCREEN_H`, `SCREEN_RATE` | `1920`, `1080`, `60` | Ausgabemodus; die Kiosk-Sitzung setzt ihn beim Start per `xrandr` (Xorg würde sonst z. B. 4K@30 wählen) |

### Verfügbare Streams auslesen

`surveillance-probe` fragt mit den Zugangsdaten aus der Konfiguration alle Kanäle und Streams des NVR ab und zeigt Codec, Auflösung, Bildrate und Profil:

```bash
sudo surveillance-probe          # Kanäle 1–8, Streams main/sub/ext
sudo surveillance-probe 1 2      # nur bestimmte Kanäle
```

Beispielausgabe:

```
Kanal  Stream Pfad                   Codec  Auflösung    FPS   Profil
1      main   h264Preview_01_main    h264   2560x1440    25    High
1      sub    h264Preview_01_sub     h264   640x480      15    High
1      ext    -                      keine Antwort
```

So wählst du die Einstellungen:
- **Codec `h264`** dekodiert der Pi 5 nur in Software → `STREAM=sub` (Standard).
- **Codec `hevc`** (H.265) kann der Pi 5 in Hardware → Hauptstreams mit `STREAM=main` und `HWDEC=drm` möglich.
- Andere Seitenverhältnisse als 16:9 (z. B. `640x480`) regelt `ASPECT`.
- Der Pfadname (`h264Preview`/`h265Preview`) ist bei Reolink nur ein Name; maßgeblich ist die Spalte *Codec*. Antwortet `h264Preview_…`, kann `CODEC=h264` bleiben.

## 7. Fernseher einrichten

**Am Pi:** Standard ist **1080p (1920x1080@60)**, auch bei 4K-Fernsehern – der Fernseher skaliert, die Kacheln bleiben gleich scharf (Substreams haben ohnehin nur 640x360), der Pi hat weniger Last, und manche Fernseher nehmen 4K am jeweiligen Eingang gar nicht an (schwarzes Bild). `install.sh` setzt den Modus an drei Stellen:

1. `/boot/firmware/cmdline.txt`: `video=HDMI-A-1:1920x1080@60D` für Konsole und Boot. Das `D` aktiviert den HDMI-Ausgang auch, wenn der Fernseher beim Booten aus ist. `HDMI-A-1` ist die Buchse **HDMI 0**.
2. `/etc/X11/xorg.conf.d/10-surveillance-monitor.conf`: `PreferredMode 1920x1080` – Xorg ignoriert `video=` und würde sonst den bevorzugten Modus des Fernsehers wählen (z. B. 3840x2160@30).
3. Die Kiosk-Sitzung setzt beim Start per `xrandr` zusätzlich `SCREEN_W`x`SCREEN_H`@`SCREEN_RATE` aus `/etc/surveillance-monitor.env`.

Andere Auflösung: `sudo HDMI_MODE=1280x720@60 bash install.sh` und `SCREEN_W`/`SCREEN_H` in der Konfiguration passend setzen. Aktuellen Modus prüfen: `sudo DISPLAY=:0 XAUTHORITY=/home/kiosk/.Xauthority xrandr | grep '\*'`.

**Am Fernseher:**
1. **Bildformat** auf *Original*, *Just Scan*, *Bildschirmanpassung* oder *1:1 Pixel* stellen (je nach Hersteller), damit die Ränder nicht abgeschnitten werden (Overscan).
2. **Bildmodus** auf *PC* oder *Spiel* stellen bzw. den HDMI-Eingang als *PC* benennen – weniger Nachbearbeitung, schärfere Schrift.
3. **Automatische Abschaltung** bei fehlendem Signal/Inaktivität (Eco/Energiesparen) deaktivieren, falls der Fernseher dauerhaft laufen soll.
4. Optional **HDMI-CEC** (*Anynet+*, *Bravia Sync*, *SimpLink* …) aktivieren, wenn der Fernseher beim Pi-Start auf den richtigen Eingang wechseln soll.

Bildschirmschoner und Energiesparen des Pi schaltet die Kiosk-Sitzung selbst ab (`xset s off -dpms`), der Mauszeiger wird ausgeblendet.

## 8. Neustart und Prüfung

```bash
sudo reboot
```

Nach etwa einer Minute erscheinen die vier Kamerabilder. Prüfen per SSH:

```bash
ps -u kiosk -o pid,cmd | grep -E 'mpv|surveillance'          # 4 mpv-Prozesse
sudo tail -n 50 /home/kiosk/.cache/surveillance-monitor.log   # Verbindungsmeldungen
id kiosk                                                      # nur Gruppen kiosk, video, render
sudo -l -U kiosk                                              # "nicht berechtigt, sudo auszuführen"
ssh kiosk@localhost                                           # muss abgelehnt werden
```

Häufige Probleme:

| Symptom | Ursache / Lösung |
|---|---|
| Schwarzer Bildschirm, kein Mauszeiger | `systemctl status lightdm`, `sudo grep -E 'autologin' /etc/lightdm/lightdm.conf` |
| `loginctl list-sessions` zeigt den Admin auf `seat0 tty1`, keine `kiosk`-Sitzung | Konsolen-Autologin aktiv, LightDM läuft nicht: `install.sh` erneut ausführen (entfernt `getty@tty1`-Autologin, aktiviert LightDM) und neu starten |
| Schwarzer Bildschirm, Log meldet Fehler | Zugangsdaten/IP in `/etc/surveillance-monitor.env`, RTSP am NVR aktiv? |
| Eine Kachel bleibt schwarz | Kamera/Kanal prüfen; das Log zeigt die Neuverbindungsversuche |
| Bild abgeschnitten | Overscan am Fernseher abschalten (Schritt 7) |
| Raster passt nicht zum Bildschirm | `SCREEN_W`/`SCREEN_H` und `HDMI_MODE` angleichen |
| Kein Bild, wenn TV später eingeschaltet wird | `D` im `video=`-Eintrag in `/boot/firmware/cmdline.txt` prüfen |

## 9. Betrieb und Wartung

Alles per SSH als Admin-Benutzer:

| Aufgabe | Befehl |
|---|---|
| Konfiguration ändern | `sudo nano /etc/surveillance-monitor.env`, danach `sudo systemctl restart lightdm` |
| Streams neu verbinden | `sudo pkill -u kiosk mpv` (Neuverbindung nach 5 s) |
| Log ansehen | `sudo tail -f /home/kiosk/.cache/surveillance-monitor.log` |
| Streams/Codecs/Auflösungen auslesen | `sudo surveillance-probe` |
| Debug-Overlay ein/aus | `sudo surveillance-debug on` / `off` |
| Projekt aktualisieren | `cd ~/RaspberryPiSurveillanceMonitor && git pull && sudo ./install.sh` |
| System aktualisieren | `sudo apt update && sudo apt full-upgrade -y && sudo reboot` |
| Anzeige kurz anhalten | `sudo systemctl stop lightdm` (starten mit `start`) |

Das Log wächst langsam (nur Verbindungsereignisse); bei Bedarf mit `sudo truncate -s 0 /home/kiosk/.cache/surveillance-monitor.log` leeren.

### Debug-Modus

```bash
sudo surveillance-debug on       # Overlay einschalten (Anzeige startet nach ~10 s neu)
sudo surveillance-debug off      # ausschalten
sudo surveillance-debug status
```

Im Debug-Modus zeigt jede Kachel oben links, jede Sekunde aktualisiert:

| Zeile | Inhalt |
|---|---|
| `Kanal 1 · Verbindung 3` | Kanal und wievielte Verbindung seit Start (steigt bei Abbrüchen) |
| `FPS 14.9 / Quelle 15` | tatsächlich angezeigte FPS (selbst gemessen) / vom Stream gemeldete FPS – „Quelle“ fehlt, wenn der Stream keine meldet |
| `h264  640x480  512 kbit/s` | Codec, Auflösung, aktuelle Bitrate des Streams |
| `Drops VO 0 / Dec 0  HW no` | verworfene Frames bei Ausgabe/Dekodierung, aktive Hardware-Dekodierung |

Die erste Kachel (oben links) zeigt zusätzlich den Zustand des Pi:

| Zeile | Inhalt |
|---|---|
| `CPU 23%  Load 0.8 0.7 0.6` | CPU-Auslastung gesamt, Load-Average |
| `Temp 52.1 °C  RAM 610/8063 MB` | SoC-Temperatur, belegter/gesamter Arbeitsspeicher |
| `Netz ↓ 2.1 ↑ 0.05 Mbit/s` | Netzwerkdurchsatz aller Schnittstellen (↑ enthält auch eine laufende VNC-Verbindung) |
| `Strom/Takt: ok` | aus `vcgencmd get_throttled`: rot `UNTERSPANNUNG`, `GEDROSSELT`, `TEMP-LIMIT`, wenn akut |

Woran man Probleme erkennt: angezeigte FPS deutlich unter Quell-FPS oder steigende Drops → Pi überlastet (Substreams nutzen); steigende Verbindungsnummer → Stream bricht ab (Netz/NVR); `UNTERSPANNUNG` → Netzteil zu schwach (offizielles 27-W-Netzteil verwenden). Im Debug-Modus schreibt mpv außerdem Warnungen ins Log. Das Overlay ist auch per VNC sichtbar.

### Fernansicht per VNC

Zeigt das Bild der `kiosk`-Sitzung, also genau das, was der Fernseher zeigt. Der VNC-Server läuft nur bei Bedarf, lauscht nur auf `localhost` des Pi und ist ausschließlich über einen SSH-Tunnel erreichbar – es wird kein zusätzlicher Port geöffnet.

1. Vom eigenen Rechner per SSH mit Tunnel anmelden:
   ```bash
   ssh -L 5900:localhost:5900 admin@cammonitor.local
   ```
2. In dieser SSH-Sitzung den VNC-Server starten:
   ```bash
   sudo surveillance-vnc             # nur ansehen
   sudo surveillance-vnc --control   # Maus/Tastatur erlauben
   ```
   Das Skript ermittelt `DISPLAY` und `XAUTHORITY` aus der laufenden `kiosk`-Sitzung. Läuft keine, zeigt es stattdessen die vorhandenen Sitzungen und Prozesse von `kiosk` zur Fehlersuche.
3. Im VNC-Viewer (z. B. TigerVNC, RealVNC Viewer) mit `localhost:5900` verbinden. Nach dem Trennen beendet sich der Server.

## 10. Manuelle Einrichtung (was install.sh tut)

Zum Nachvollziehen oder für eine Einrichtung ohne Skript – alle Befehle als Admin-Benutzer per SSH im Repo-Verzeichnis:

```bash
# 1. Pakete
sudo apt update
sudo apt install -y mpv ffmpeg xserver-xorg x11-xserver-utils unclutter x11vnc fonts-dejavu-core

# 2. Kiosk-Benutzer: ohne Passwort, gesperrt, nur GPU-Gruppen, privates Home
sudo adduser --disabled-password --gecos "Surveillance Monitor" kiosk
sudo passwd -l kiosk
sudo usermod -aG video,render kiosk
sudo chmod 700 /home/kiosk
id kiosk        # darf weder sudo noch adm enthalten

# 3. Skripte (gehören root, kiosk darf sie nur ausführen)
sudo install -o root -g root -m 755 bin/surveillance-monitor.sh /usr/local/bin/surveillance-monitor
sudo install -o root -g root -m 755 bin/surveillance-session.sh /usr/local/bin/surveillance-session
sudo install -o root -g root -m 755 bin/surveillance-vnc.sh /usr/local/bin/surveillance-vnc
sudo install -o root -g root -m 755 bin/surveillance-probe.sh /usr/local/bin/surveillance-probe
sudo install -o root -g root -m 755 bin/surveillance-debug.sh /usr/local/bin/surveillance-debug
sudo install -D -o root -g root -m 644 share/debug-overlay.lua /usr/local/share/surveillance-monitor/debug-overlay.lua

# 4. Konfiguration (root:kiosk 640 – lesbar für kiosk, nicht änderbar)
sudo install -o root -g kiosk -m 640 config/surveillance-monitor.env.example /etc/surveillance-monitor.env

# 5. X11-Kiosk-Sitzung
sudo tee /usr/share/xsessions/surveillance-kiosk.desktop >/dev/null <<'EOF'
[Desktop Entry]
Name=Surveillance Kiosk
Comment=Vier Kamera-Streams im 2x2-Raster
Exec=/usr/local/bin/surveillance-session
Type=Application
EOF

# 6. Autologin: in /etc/lightdm/lightdm.conf im Abschnitt [Seat:*] setzen
sudo cp /etc/lightdm/lightdm.conf /etc/lightdm/lightdm.conf.bak-surveillance
sudo nano /etc/lightdm/lightdm.conf
#   autologin-user=kiosk
#   autologin-session=surveillance-kiosk
#   autologin-user-timeout=0
sudo systemctl set-default graphical.target
sudo systemctl enable lightdm
# Konsolen-Autologin des Admins auf tty1 entfernen (falls per raspi-config gesetzt)
sudo rm -f /etc/systemd/system/getty@tty1.service.d/autologin.conf
sudo systemctl daemon-reload

# 7. SSH aktiv lassen, aber kiosk aussperren
echo "DenyUsers kiosk" | sudo tee /etc/ssh/sshd_config.d/50-surveillance-monitor.conf
sudo systemctl enable --now ssh
sudo systemctl reload ssh

# 8. HDMI-Modus: an die (einzige) Zeile von cmdline.txt anhängen
sudo cp /boot/firmware/cmdline.txt /boot/firmware/cmdline.txt.bak-surveillance
sudo sed -i '1s/$/ video=HDMI-A-1:1920x1080@60D/' /boot/firmware/cmdline.txt

# 9. 1080p auch als Standard für Xorg (ignoriert video= sonst)
sudo mkdir -p /etc/X11/xorg.conf.d
sudo tee /etc/X11/xorg.conf.d/10-surveillance-monitor.conf >/dev/null <<'EOF'
Section "Monitor"
    Identifier "HDMI-1"
    Option "PreferredMode" "1920x1080"
EndSection
EOF

sudo reboot
```

Empfohlen zusätzlich (nicht Teil von `install.sh`): SSH nur per Schlüssel erlauben – erst prüfen, dass die Schlüssel-Anmeldung funktioniert, dann in `/etc/ssh/sshd_config.d/50-surveillance-monitor.conf` die Zeile `PasswordAuthentication no` ergänzen und `sudo systemctl reload ssh`.

## 11. Rückgängig machen

```bash
sudo cp /etc/lightdm/lightdm.conf.bak-surveillance /etc/lightdm/lightdm.conf
sudo cp /boot/firmware/cmdline.txt.bak-surveillance /boot/firmware/cmdline.txt
sudo rm /usr/share/xsessions/surveillance-kiosk.desktop /etc/ssh/sshd_config.d/50-surveillance-monitor.conf /etc/X11/xorg.conf.d/10-surveillance-monitor.conf
sudo rm /usr/local/bin/surveillance-monitor /usr/local/bin/surveillance-session /usr/local/bin/surveillance-vnc /usr/local/bin/surveillance-probe /usr/local/bin/surveillance-debug /etc/surveillance-monitor.env
sudo rm -r /usr/local/share/surveillance-monitor
sudo deluser --remove-home kiosk
sudo reboot
```
