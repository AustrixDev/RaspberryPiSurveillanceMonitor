#!/usr/bin/env bash
# Startet bei Bedarf einen VNC-Server auf der X11-Sitzung des Kiosk-Benutzers.
# Lauscht nur auf localhost – Zugriff ausschließlich über einen SSH-Tunnel:
#   Windows/Linux:  ssh -L 5900:localhost:5900 <admin>@<pi>
#   auf dem Pi:     sudo surveillance-vnc            (nur ansehen)
#                   sudo surveillance-vnc --control  (Maus/Tastatur erlauben)
#   VNC-Viewer:     localhost:5900
# Der Server beendet sich, sobald der Viewer trennt.
set -euo pipefail

KIOSK_USER="${KIOSK_USER:-kiosk}"
VIEWONLY="-viewonly"
[ "${1:-}" = "--control" ] && VIEWONLY=""

if [ "$(id -u)" -ne 0 ]; then
  echo "Bitte mit sudo ausführen: sudo surveillance-vnc" >&2
  exit 1
fi
command -v x11vnc >/dev/null || { echo "x11vnc fehlt: sudo apt install x11vnc" >&2; exit 1; }

# DISPLAY und XAUTHORITY aus einem Prozess der Kiosk-Sitzung lesen.
pid="$(pgrep -u "$KIOSK_USER" -f /usr/local/bin/surveillance-session | head -n1 || true)"
if [ -z "$pid" ]; then
  # Fallback: irgendein Prozess des Kiosk-Benutzers mit DISPLAY
  for p in $(pgrep -u "$KIOSK_USER" || true); do
    if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -q '^DISPLAY='; then pid="$p"; break; fi
  done
fi

if [ -z "$pid" ]; then
  echo "Keine laufende X11-Sitzung von '$KIOSK_USER' gefunden." >&2
  echo >&2
  echo "Sitzungen:" >&2
  loginctl list-sessions --no-legend >&2 || true
  echo >&2
  echo "Prozesse von $KIOSK_USER:" >&2
  ps -u "$KIOSK_USER" -o pid,cmd >&2 || true
  echo >&2
  echo "Prüfen: sudo tail -40 /var/log/lightdm/lightdm.log; grep autologin /etc/lightdm/lightdm.conf" >&2
  exit 1
fi

env_of() { tr '\0' '\n' < "/proc/$pid/environ" | sed -n "s/^$1=//p" | head -n1; }
DISP="$(env_of DISPLAY)"
XAUTH="$(env_of XAUTHORITY)"
[ -n "$XAUTH" ] || XAUTH="$(getent passwd "$KIOSK_USER" | cut -d: -f6)/.Xauthority"

echo "Kiosk-Sitzung: PID $pid, DISPLAY=$DISP, XAUTHORITY=$XAUTH"
echo "VNC auf localhost:5900 – im Viewer über den SSH-Tunnel mit localhost:5900 verbinden."
exec x11vnc -display "$DISP" -auth "$XAUTH" -localhost -rfbport 5900 -once -nopw -quiet $VIEWONLY
