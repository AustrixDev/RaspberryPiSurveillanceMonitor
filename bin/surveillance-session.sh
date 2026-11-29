#!/bin/sh
# X11-Sitzung des Kiosk-Benutzers: kein Desktop, kein Fenstermanager, kein Terminal –
# nur die vier Kamera-Fenster auf schwarzem Hintergrund.

xset s off s noblank -dpms      # Bildschirmschoner und Energiesparen aus
xsetroot -solid black
if command -v unclutter >/dev/null 2>&1; then
  unclutter -idle 1 -root &     # Mauszeiger ausblenden
fi

# Monitor in eigener Prozessgruppe starten; endet er (z. B. Konfigurationsfehler),
# nach 10 s neu starten statt die Sitzung zu beenden.
while true; do
  setsid -w /usr/local/bin/surveillance-monitor
  sleep 10
done
