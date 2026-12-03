#!/usr/bin/env bash
# Richtet den Raspberry Pi als Überwachungsmonitor ein:
#  - eigener Benutzer ohne sudo, ohne Passwort, ohne SSH-Zugang
#  - eigene X11-Kiosk-Sitzung (kein Desktop, kein Terminal), Autologin per LightDM
#  - Skripte und Konfiguration gehören root, der Kiosk-Benutzer kann sie nur lesen
# Aufruf als Admin-Benutzer aus dem Repo heraus: sudo ./install.sh
set -euo pipefail
cd "$(dirname "$0")"

if [ "$(id -u)" -ne 0 ]; then
  echo "Bitte mit sudo ausführen: sudo ./install.sh" >&2
  exit 1
fi

KIOSK_USER="${KIOSK_USER:-kiosk}"
CONF=/etc/surveillance-monitor.env
LIGHTDM_CONF=/etc/lightdm/lightdm.conf
SESSION_NAME=surveillance-kiosk

if [ ! -f "$LIGHTDM_CONF" ]; then
  echo "$LIGHTDM_CONF fehlt – benötigt wird Raspberry Pi OS mit Desktop (LightDM)." >&2
  exit 1
fi

echo "==> Pakete installieren"
apt-get update
apt-get install -y mpv ffmpeg xserver-xorg x11-xserver-utils unclutter x11vnc fonts-dejavu-core \
  python3-fastapi python3-uvicorn xdotool v4l-utils

if [ "$KIOSK_USER" = "${SUDO_USER:-}" ] || [ "$KIOSK_USER" = root ]; then
  echo "Fehler: Der Kiosk-Benutzer muss ein anderer sein als der Admin-Benutzer." >&2
  exit 1
fi

echo "==> Benutzer '$KIOSK_USER'"
if ! id "$KIOSK_USER" >/dev/null 2>&1; then
  adduser --disabled-password --gecos "Surveillance Monitor" "$KIOSK_USER"
fi
if id -nG "$KIOSK_USER" | tr ' ' '\n' | grep -qxE 'sudo|adm|admin|wheel'; then
  echo "Fehler: '$KIOSK_USER' ist Mitglied einer Admin-Gruppe – bitte entfernen." >&2
  exit 1
fi
passwd -l "$KIOSK_USER" >/dev/null        # keine Passwort-Anmeldung
usermod -aG video,render "$KIOSK_USER"    # nur GPU/Video-Zugriff
chmod 700 "/home/$KIOSK_USER"

echo "==> Skripte nach /usr/local/bin (root-eigen, nicht änderbar für $KIOSK_USER)"
install -o root -g root -m 755 bin/surveillance-monitor.sh /usr/local/bin/surveillance-monitor
install -o root -g root -m 755 bin/surveillance-session.sh /usr/local/bin/surveillance-session
install -o root -g root -m 755 bin/surveillance-vnc.sh /usr/local/bin/surveillance-vnc
install -o root -g root -m 755 bin/surveillance-probe.sh /usr/local/bin/surveillance-probe
install -o root -g root -m 755 bin/surveillance-debug.sh /usr/local/bin/surveillance-debug
install -D -o root -g root -m 644 share/debug-overlay.lua /usr/local/share/surveillance-monitor/debug-overlay.lua
install -o root -g root -m 755 bin/surveillance-api.sh /usr/local/bin/surveillance-api
install -D -o root -g root -m 644 lib/surveillance_api.py /usr/local/lib/surveillance-monitor/surveillance_api.py

echo "==> Konfiguration $CONF"
if [ ! -f "$CONF" ]; then
  install -o root -g "$KIOSK_USER" -m 640 config/surveillance-monitor.env.example "$CONF"
  echo "    angelegt – bitte NVR-Daten eintragen: sudo nano $CONF"
else
  chown root:"$KIOSK_USER" "$CONF"
  chmod 640 "$CONF"
  echo "    existiert bereits, Inhalt bleibt unverändert."
fi

echo "==> REST-API"
# Beim ersten Mal: API einschalten und zufälligen Token erzeugen (bestehende Werte bleiben).
if ! grep -qE '^API_TOKEN=.+' "$CONF"; then
  API_TOKEN_NEW="$(python3 -c 'import secrets; print(secrets.token_hex(24))')"
  sed -i -E '/^#?API_TOKEN=/d' "$CONF"
  printf '\n# REST-API (von install.sh ergänzt)\nAPI_TOKEN=%s\n' "$API_TOKEN_NEW" >> "$CONF"
  grep -qE '^API_ENABLED=' "$CONF" || echo "API_ENABLED=1" >> "$CONF"
  echo "    Token erzeugt – anzeigen mit: sudo grep API_TOKEN $CONF"
else
  echo "    Token vorhanden, bleibt unverändert."
fi

echo "==> X11-Kiosk-Sitzung"
cat > "/usr/share/xsessions/$SESSION_NAME.desktop" <<EOF
[Desktop Entry]
Name=Surveillance Kiosk
Comment=Vier Kamera-Streams im 2x2-Raster
Exec=/usr/local/bin/surveillance-session
Type=Application
EOF

echo "==> LightDM-Autologin für '$KIOSK_USER'"
[ -f "$LIGHTDM_CONF.bak-surveillance" ] || cp "$LIGHTDM_CONF" "$LIGHTDM_CONF.bak-surveillance"
set_seat_option() {
  local key="$1" value="$2"
  if grep -qE "^#?$key=" "$LIGHTDM_CONF"; then
    sed -i -E "s|^#?$key=.*|$key=$value|" "$LIGHTDM_CONF"
  else
    sed -i "/^\[Seat:\*\]/a $key=$value" "$LIGHTDM_CONF"
  fi
}
set_seat_option autologin-user "$KIOSK_USER"
set_seat_option autologin-session "$SESSION_NAME"
set_seat_option autologin-user-timeout 0
systemctl set-default graphical.target >/dev/null
systemctl enable lightdm >/dev/null

echo "==> Konsolen-Autologin entfernen"
# raspi-config "Console Autologin" meldet den Admin-Benutzer auf tty1 an – am
# Fernseher hätte jeder mit Tastatur eine Shell mit sudo-Rechten.
GETTY_AUTOLOGIN=/etc/systemd/system/getty@tty1.service.d/autologin.conf
if [ -f "$GETTY_AUTOLOGIN" ]; then
  rm -f "$GETTY_AUTOLOGIN"
  systemctl daemon-reload
  echo "    $GETTY_AUTOLOGIN entfernt"
fi

echo "==> SSH aktivieren, Zugang für '$KIOSK_USER' sperren"
mkdir -p /etc/ssh/sshd_config.d
echo "DenyUsers $KIOSK_USER" > /etc/ssh/sshd_config.d/50-surveillance-monitor.conf
systemctl enable --now ssh >/dev/null
systemctl reload ssh

echo "==> HDMI-Ausgabe für den Fernseher"
# video=HDMI-A-1:<Modus>D legt Auflösung/Bildrate fest und aktiviert den Ausgang auch,
# wenn der Fernseher beim Booten aus ist (sonst bleibt das Bild schwarz).
# HDMI_MODE=none überspringt diesen Schritt.
HDMI_MODE="${HDMI_MODE:-1920x1080@60}"
CMDLINE=/boot/firmware/cmdline.txt
if [ "$HDMI_MODE" != "none" ] && [ -f "$CMDLINE" ]; then
  [ -f "$CMDLINE.bak-surveillance" ] || cp "$CMDLINE" "$CMDLINE.bak-surveillance"
  sed -i -E 's/ ?video=HDMI-A-1:[^ ]*//' "$CMDLINE"
  sed -i -E "1s/\$/ video=HDMI-A-1:${HDMI_MODE}D/" "$CMDLINE"
  echo "    $CMDLINE: video=HDMI-A-1:${HDMI_MODE}D (Original: $CMDLINE.bak-surveillance)"
fi

# Xorg ignoriert video= und wählt sonst den bevorzugten Modus des Fernsehers
# (bei 4K-Geräten 3840x2160@30). PreferredMode macht 1080p zum Standard für X.
XORG_MONITOR=/etc/X11/xorg.conf.d/10-surveillance-monitor.conf
if [ "$HDMI_MODE" != "none" ]; then
  mkdir -p /etc/X11/xorg.conf.d
  cat > "$XORG_MONITOR" <<EOF
# Angelegt von RaspberryPiSurveillanceMonitor/install.sh
Section "Monitor"
    Identifier "HDMI-1"
    Option "PreferredMode" "${HDMI_MODE%@*}"
EndSection
Section "Monitor"
    Identifier "HDMI-2"
    Option "PreferredMode" "${HDMI_MODE%@*}"
EndSection
EOF
  echo "    $XORG_MONITOR: PreferredMode ${HDMI_MODE%@*}"
fi

echo
echo "Fertig."
echo "  1. NVR-Daten eintragen:   sudo nano $CONF"
echo "  2. Neu starten:           sudo reboot"
echo "Log: /home/$KIOSK_USER/.cache/surveillance-monitor.log  (lesen mit sudo)"
echo "Der Admin-Benutzer meldet sich künftig nicht mehr automatisch am Desktop an;"
echo "Verwaltung per SSH. Original-LightDM-Konfiguration: $LIGHTDM_CONF.bak-surveillance"
echo "Fernansicht: ssh -L 5900:localhost:5900 <admin>@<pi>, dann sudo surveillance-vnc"
echo "REST-API: http://<pi>:${API_PORT:-8080}/docs  (Token: sudo grep API_TOKEN $CONF)"
