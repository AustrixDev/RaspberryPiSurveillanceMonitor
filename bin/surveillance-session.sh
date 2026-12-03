#!/bin/sh
# X11-Sitzung des Kiosk-Benutzers: kein Desktop, kein Fenstermanager, kein Terminal –
# nur die vier Kamera-Fenster auf schwarzem Hintergrund.

mkdir -p "$HOME/.cache"
exec >>"$HOME/.cache/surveillance-monitor.log" 2>&1
echo "$(date '+%F %T') Kiosk-Sitzung gestartet (DISPLAY=$DISPLAY)"

# Auflösung fest setzen: Xorg wählt sonst den bevorzugten Modus des Fernsehers
# (bei 4K-Geräten 3840x2160@30) und ignoriert video= aus cmdline.txt.
SCREEN_W=1920 SCREEN_H=1080 SCREEN_RATE=60
# shellcheck disable=SC1091
[ -r /etc/surveillance-monitor.env ] && . /etc/surveillance-monitor.env
OUTPUT="$(xrandr --query | awk '/ connected/ {print $1; exit}')"
if [ -n "$OUTPUT" ]; then
  if xrandr --output "$OUTPUT" --mode "${SCREEN_W}x${SCREEN_H}" --rate "${SCREEN_RATE:-60}"; then
    echo "$(date '+%F %T') $OUTPUT auf ${SCREEN_W}x${SCREEN_H}@${SCREEN_RATE:-60} gesetzt"
  else
    echo "$(date '+%F %T') WARNUNG: ${SCREEN_W}x${SCREEN_H}@${SCREEN_RATE:-60} auf $OUTPUT nicht möglich"
  fi
else
  echo "$(date '+%F %T') WARNUNG: kein verbundener Ausgang gefunden (Fernseher aus?)"
fi

xset s off s noblank -dpms      # Bildschirmschoner und Energiesparen aus
xsetroot -solid black
if command -v unclutter >/dev/null 2>&1; then
  unclutter -idle 1 -root &     # Mauszeiger ausblenden
fi

# REST-API (optional, API_ENABLED=1): eigene Neustart-Schleife, unabhängig vom Monitor.
if [ "${API_ENABLED:-0}" = 1 ] && [ -x /usr/local/bin/surveillance-api ]; then
  (
    while true; do
      /usr/local/bin/surveillance-api
      echo "$(date '+%F %T') REST-API beendet (Code $?), Neustart in 10 s"
      sleep 10
    done
  ) &
fi

# Monitor in eigener Prozessgruppe starten; endet er (z. B. Konfigurationsfehler),
# nach 10 s neu starten statt die Sitzung zu beenden.
while true; do
  setsid -w /usr/local/bin/surveillance-monitor
  sleep 10
done
