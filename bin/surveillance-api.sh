#!/usr/bin/env bash
# Startet die REST-API (FastAPI/uvicorn) als Kiosk-Benutzer in der Kiosk-Sitzung.
# Übergibt die Konfiguration als Umgebungsvariablen, damit Shell-Syntax (Anführungszeichen
# im Passwort usw.) genau wie im Monitor-Skript ausgewertet wird.
set -euo pipefail

CONFIG="${MONITOR_CONFIG:-/etc/surveillance-monitor.env}"
if [ ! -r "$CONFIG" ]; then
  echo "$CONFIG fehlt oder ist nicht lesbar für $(id -un)" >&2
  exit 1
fi
set -a
# shellcheck disable=SC1090
. "$CONFIG"
set +a

exec python3 /usr/local/lib/surveillance-monitor/surveillance_api.py
