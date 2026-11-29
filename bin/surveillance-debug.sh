#!/usr/bin/env bash
# Schaltet das Debug-Overlay (FPS/Bitrate je Kachel, CPU/Temperatur/Netz) ein oder aus.
#   sudo surveillance-debug on | off | status
# Setzt DEBUG in /etc/surveillance-monitor.env und startet die Anzeige neu (~10 s).
set -euo pipefail

CONF="${MONITOR_CONFIG:-/etc/surveillance-monitor.env}"
KIOSK_USER="${KIOSK_USER:-kiosk}"

if [ "$(id -u)" -ne 0 ]; then
  echo "Bitte mit sudo ausführen: sudo surveillance-debug on|off|status" >&2
  exit 1
fi

set_debug() {
  if grep -qE '^#?DEBUG=' "$CONF"; then
    sed -i -E "s/^#?DEBUG=.*/DEBUG=$1/" "$CONF"
  else
    printf '\nDEBUG=%s\n' "$1" >> "$CONF"
  fi
}

restart_display() {
  # Beendet den Monitor; die Kiosk-Sitzung startet ihn nach 10 s mit neuer Konfiguration.
  if pkill -u "$KIOSK_USER" -f /usr/local/bin/surveillance-monitor; then
    echo "Anzeige wird neu gestartet (ca. 10 s)."
  else
    echo "Monitor läuft gerade nicht – Einstellung gilt beim nächsten Start."
  fi
}

case "${1:-status}" in
  on)  set_debug 1; echo "Debug-Overlay: an";  restart_display ;;
  off) set_debug 0; echo "Debug-Overlay: aus"; restart_display ;;
  status)
    if grep -qE '^DEBUG=1' "$CONF"; then echo "Debug-Overlay: an"; else echo "Debug-Overlay: aus"; fi ;;
  *) echo "Aufruf: sudo surveillance-debug on|off|status" >&2; exit 1 ;;
esac
