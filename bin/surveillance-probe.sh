#!/usr/bin/env bash
# Listet die Streams des Reolink NVR mit Codec, Auflösung, Bildrate und Profil auf.
#   sudo surveillance-probe            # Kanäle 1–8, Streams main/sub/ext
#   sudo surveillance-probe 1 2        # nur Kanäle 1 und 2
# Zugangsdaten kommen aus /etc/surveillance-monitor.env (daher sudo).
set -uo pipefail

CONFIG="${MONITOR_CONFIG:-/etc/surveillance-monitor.env}"
if [ ! -r "$CONFIG" ]; then
  echo "$CONFIG nicht lesbar – bitte mit sudo ausführen." >&2
  exit 1
fi
# shellcheck disable=SC1090
. "$CONFIG"
: "${NVR_HOST:?NVR_HOST fehlt in $CONFIG}"
: "${NVR_USER:?NVR_USER fehlt in $CONFIG}"
: "${NVR_PASS:?NVR_PASS fehlt in $CONFIG}"
NVR_PORT="${NVR_PORT:-554}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-8}"
command -v ffprobe >/dev/null || { echo "ffprobe fehlt: sudo apt install ffmpeg" >&2; exit 1; }

if [ "$#" -gt 0 ]; then CHANNEL_LIST=("$@"); else CHANNEL_LIST=(1 2 3 4 5 6 7 8); fi
STREAMS=(main sub ext)   # ext = "Ausgewogen" (nicht bei allen Kameras vorhanden)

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

# Gibt "codec|profil|breite|höhe|fps" aus oder nichts, wenn der Stream nicht antwortet.
probe() {
  local out codec profile w h rate num den fps
  out="$(timeout "$PROBE_TIMEOUT" ffprobe -v error -rtsp_transport tcp -timeout 5000000 \
          -select_streams v:0 \
          -show_entries stream=codec_name,profile,width,height,avg_frame_rate,r_frame_rate \
          -of default=noprint_wrappers=1 "$1" 2>/dev/null)" || return 1
  [ -n "$out" ] || return 1
  codec="$(sed -n 's/^codec_name=//p' <<< "$out")"
  profile="$(sed -n 's/^profile=//p' <<< "$out")"
  w="$(sed -n 's/^width=//p' <<< "$out")"
  h="$(sed -n 's/^height=//p' <<< "$out")"
  rate="$(sed -n 's/^avg_frame_rate=//p' <<< "$out")"
  [ "$rate" = "0/0" ] || [ -z "$rate" ] && rate="$(sed -n 's/^r_frame_rate=//p' <<< "$out")"
  num="${rate%/*}"; den="${rate#*/}"
  if [ -n "$num" ] && [ -n "$den" ] && [ "$den" != 0 ]; then
    fps="$(awk -v n="$num" -v d="$den" 'BEGIN { printf "%.0f", n / d }')"
  else
    fps="?"
  fi
  printf '%s|%s|%s|%s|%s' "$codec" "$profile" "$w" "$h" "$fps"
}

echo "NVR $NVR_HOST:$NVR_PORT – Kanäle ${CHANNEL_LIST[*]} (Timeout ${PROBE_TIMEOUT}s pro Stream)"
echo
# %-13s: "Auflösung" enthält ein 2-Byte-Zeichen, printf zählt Bytes
printf '%-6s %-6s %-22s %-6s %-13s %-5s %s\n' Kanal Stream Pfad Codec Auflösung FPS Profil
printf '%-6s %-6s %-22s %-6s %-12s %-5s %s\n' ----- ------ ---------------------- ------ ------------ ----- ------

for ch in "${CHANNEL_LIST[@]}"; do
  for st in "${STREAMS[@]}"; do
    found=""
    # Reolink akzeptiert meist beide Präfixe; das erste, das antwortet, wird angezeigt.
    for prefix in h264 h265; do
      path="$(printf '%sPreview_%02d_%s' "$prefix" "$ch" "$st")"
      if res="$(probe "rtsp://$AUTH@$NVR_HOST:$NVR_PORT/$path")"; then
        IFS='|' read -r codec profile w h fps <<< "$res"
        printf '%-6s %-6s %-22s %-6s %-12s %-5s %s\n' "$ch" "$st" "$path" "$codec" "${w}x${h}" "$fps" "$profile"
        found=1
        break
      fi
    done
    [ -n "$found" ] || printf '%-6s %-6s %-22s %s\n' "$ch" "$st" "-" "keine Antwort"
  done
done

echo
echo "Hinweise:"
echo " - Codec h264 läuft auf dem Pi 5 nur in Software: für 4 Kacheln die Substreams nutzen (STREAM=sub)."
echo " - Codec hevc (H.265) kann der Pi 5 in Hardware: Hauptstreams mit STREAM=main, HWDEC=drm möglich."
echo " - Der Pfad-Präfix (h264Preview/h265Preview) ist bei Reolink nur ein Name; maßgeblich ist die Spalte Codec."
