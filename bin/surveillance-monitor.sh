#!/usr/bin/env bash
# Zeigt 4 RTSP-Streams eines Reolink NVR als 2x2-Raster auf dem Bildschirm.
# Pro Kamera ein eigener mpv-Prozess mit eigener Neustart-Schleife: fällt eine
# Kamera aus, bleibt nur ihre Kachel schwarz, die anderen laufen weiter.
set -uo pipefail

CONFIG="${MONITOR_CONFIG:-/etc/surveillance-monitor.env}"

# Ohne Terminal (Autostart) von Anfang an in eine Logdatei schreiben, damit auch
# Konfigurationsfehler dort landen.
LOG_FILE="${LOG_FILE:-$HOME/.cache/surveillance-monitor.log}"
if [ ! -t 1 ]; then
  mkdir -p "$(dirname "$LOG_FILE")"
  exec >>"$LOG_FILE" 2>&1
fi

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

if [ -r "$CONFIG" ]; then
  # shellcheck disable=SC1090
  . "$CONFIG"
else
  log "FEHLER: $CONFIG fehlt oder ist nicht lesbar für $(id -un)"
fi

: "${NVR_HOST:?NVR_HOST fehlt in $CONFIG}"
: "${NVR_USER:?NVR_USER fehlt in $CONFIG}"
: "${NVR_PASS:?NVR_PASS fehlt in $CONFIG}"
NVR_PORT="${NVR_PORT:-554}"
CHANNELS="${CHANNELS:-1 2 3 4}"   # Reihenfolge: oben-links, oben-rechts, unten-links, unten-rechts
STREAM="${STREAM:-sub}"           # sub (empfohlen) | main
CODEC="${CODEC:-h264}"            # Pfad-Präfix der Reolink-URL: h264 | h265
SCREEN_W="${SCREEN_W:-1920}"
SCREEN_H="${SCREEN_H:-1080}"
RETRY_DELAY="${RETRY_DELAY:-5}"
# Hardware-Dekodierung: Der Pi 5 kann nur H.265 (HEVC) in Hardware. Für H.264 (Substreams)
# bringt das Ausprobieren nur Fehlermeldungen (CUDA/Vulkan/VDPAU) -> Software.
# Für H.265-Hauptstreams HWDEC=drm setzen.
HWDEC="${HWDEC:-no}"
# Bilder, deren Seitenverhältnis nicht zur Kachel passt (z. B. 4:3 in 16:9):
#   stretch = auf Kachelgröße ziehen (alles sichtbar, leicht verzerrt)
#   fill    = Kachel füllen, Rand wird beschnitten (unverzerrt)
#   fit     = vollständig, unverzerrt, mit schwarzen Rändern
ASPECT="${ASPECT:-stretch}"
case "$ASPECT" in
  stretch) ASPECT_OPTS=(--keepaspect=no) ;;
  fill)    ASPECT_OPTS=(--panscan=1.0) ;;
  fit)     ASPECT_OPTS=() ;;
  *) log "WARNUNG: unbekanntes ASPECT='$ASPECT', verwende stretch"; ASPECT_OPTS=(--keepaspect=no) ;;
esac

# Debug-Overlay: Das Lua-Skript wird immer geladen (es liefert auch Messwerte für die
# REST-API) und nur bei DEBUG=1 bzw. per API eingeblendet.
DEBUG="${DEBUG:-0}"
DEBUG_SCRIPT="${DEBUG_SCRIPT:-/usr/local/share/surveillance-monitor/debug-overlay.lua}"
MSG_LEVEL="all=error"
[ "$DEBUG" = 1 ] && MSG_LEVEL="all=warn"
if [ ! -r "$DEBUG_SCRIPT" ]; then
  log "WARNUNG: $DEBUG_SCRIPT fehlt, Debug-Overlay und Messwerte deaktiviert"
  DEBUG_SCRIPT=""
fi

# Laufzeit-Zustand, den die REST-API setzt (gilt bis zum Neustart des Monitors):
#   debug     – 0/1, überschreibt DEBUG für neu verbundene Kacheln
#   enlarged  – Nummer der Kachel (0–3), die gerade auf Vollbild vergrößert ist
#   slotN.sock – mpv-IPC-Socket je Kachel
RUNTIME_DIR="${XDG_RUNTIME_DIR:-$HOME/.cache}/surveillance"
mkdir -p "$RUNTIME_DIR"
chmod 700 "$RUNTIME_DIR"
rm -f "$RUNTIME_DIR/debug" "$RUNTIME_DIR/enlarged"

read -r -a CH <<< "$CHANNELS"
if [ "${#CH[@]}" -ne 4 ]; then
  log "FEHLER: CHANNELS braucht genau 4 Kanäle (ist: '$CHANNELS')"
  exit 1
fi

# Sonderzeichen in Benutzer/Passwort (@ : / # ...) würden die URL zerbrechen.
urlencode() {
  local LC_ALL=C s="$1" out="" c i
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9._~-]) out+="$c" ;;
      *) printf -v c '%%%02X' "'$c"; out+="$c" ;;
    esac
  done
  printf '%s' "$out"
}

AUTH="$(urlencode "$NVR_USER"):$(urlencode "$NVR_PASS")"
url() { printf 'rtsp://%s@%s:%s/%sPreview_%02d_%s' "$AUTH" "$NVR_HOST" "$NVR_PORT" "$CODEC" "$1" "$STREAM"; }

TILE_W=$((SCREEN_W / 2))
TILE_H=$((SCREEN_H / 2))

# Eine Kachel (Slot 0–3: oben-links, oben-rechts, unten-links, unten-rechts).
run_camera() {
  local slot="$1" ch="${CH[$1]}" attempt=0 rc visible geometry
  local x=$(( (slot % 2) * TILE_W )) y=$(( (slot / 2) * TILE_H ))
  local -a script_opts=()
  while true; do
    attempt=$((attempt + 1))
    log "Kanal $ch: verbinde (Versuch $attempt)"

    visible="$DEBUG"
    [ -r "$RUNTIME_DIR/debug" ] && visible="$(cat "$RUNTIME_DIR/debug")"
    geometry="${TILE_W}x${TILE_H}+${x}+${y}"
    if [ "$(cat "$RUNTIME_DIR/enlarged" 2>/dev/null)" = "$slot" ]; then
      geometry="${SCREEN_W}x${SCREEN_H}+0+0"
    fi
    script_opts=()
    if [ -n "$DEBUG_SCRIPT" ]; then
      # Systemwerte (CPU, Temperatur, Netz) nur auf der ersten Kachel anzeigen.
      script_opts=(
        --script="$DEBUG_SCRIPT"
        --script-opts="debugoverlay-visible=$([ "$visible" = 1 ] && echo yes || echo no),debugoverlay-system=$([ "$slot" = 0 ] && echo yes || echo no),debugoverlay-channel=$ch,debugoverlay-attempt=$attempt"
      )
    fi

    mpv --no-config \
        --title="Kamera $ch" \
        --x11-name="surveillance-slot$slot" \
        --input-ipc-server="$RUNTIME_DIR/slot$slot.sock" \
        --geometry="$geometry" \
        --no-border --keepaspect-window=no "${ASPECT_OPTS[@]}" \
        --no-osc --osd-level=0 --no-input-default-bindings --cursor-autohide=always \
        --no-audio --profile=low-latency --cache=no --framedrop=vo \
        --hwdec="$HWDEC" \
        --demuxer-lavf-o=rtsp_transport=tcp \
        --network-timeout=10 \
        --msg-level="$MSG_LEVEL" \
        "${script_opts[@]}" \
        "$(url "$ch")"
    rc=$?
    log "Kanal $ch: mpv beendet (Code $rc), neuer Versuch in ${RETRY_DELAY}s"
    sleep "$RETRY_DELAY"
  done
}

# Beim Beenden alle Kamera-Prozesse mitnehmen.
trap 'trap - INT TERM EXIT; kill 0' INT TERM EXIT

log "Start: $NVR_HOST, Kanäle ${CH[*]}, Stream $STREAM, ${SCREEN_W}x${SCREEN_H}, Debug $DEBUG"
for slot in 0 1 2 3; do
  run_camera "$slot" &
done
wait
