#!/bin/bash
#
# screenshot-timer — capture the full screen on a fixed interval.
#
#   ./screenshot-timer.sh                     # every 5s -> ~/Pictures/ScreenshotTimer
#   ./screenshot-timer.sh -i 10 -o ~/Desktop/shots
#   ./screenshot-timer.sh -f jpg -k 500       # jpg, keep only the newest 500
#
# Stop with Ctrl+C. Needs Screen Recording permission for whichever app runs it
# (System Settings > Privacy & Security > Screen & System Audio Recording).

set -uo pipefail

INTERVAL=5
OUTDIR="$HOME/Pictures/ScreenshotTimer"
FORMAT=png
KEEP=0          # 0 = keep everything
QUIET=0

usage() {
  cat <<'USAGE'
Usage: screenshot-timer.sh [options]

  -i SECONDS   whole seconds between captures (default: 5)
  -o DIR       output directory (default: ~/Pictures/ScreenshotTimer)
  -f FORMAT    png | jpg | tiff | pdf (default: png)
  -k N         keep only the N newest screenshots (default: keep all)
  -q           quiet; do not print a line per capture
  -h           show this help
USAGE
}

while getopts ":i:o:f:k:qh" opt; do
  case "$opt" in
    i) INTERVAL="$OPTARG" ;;
    o) OUTDIR="$OPTARG" ;;
    f) FORMAT="$OPTARG" ;;
    k) KEEP="$OPTARG" ;;
    q) QUIET=1 ;;
    h) usage; exit 0 ;;
    \?) echo "unknown option: -$OPTARG" >&2; usage >&2; exit 2 ;;
    :)  echo "option -$OPTARG needs a value" >&2; exit 2 ;;
  esac
done

[[ "$INTERVAL" =~ ^[0-9]+$ ]] && (( INTERVAL >= 1 )) || { echo "-i must be a whole number of seconds, 1 or more" >&2; exit 2; }
[[ "$KEEP" =~ ^[0-9]+$ ]] || { echo "-k must be a whole number" >&2; exit 2; }
case "$FORMAT" in png|jpg|tiff|pdf) ;; *) echo "format must be png, jpg, tiff or pdf" >&2; exit 2 ;; esac

mkdir -p "$OUTDIR" || exit 1

# Each attached display gets its own file per capture. system_profiler is slow,
# so check at startup and then only every few minutes, to notice a monitor
# being plugged in without paying the cost on every tick.
display_count() {
  local n
  n=$(system_profiler SPDisplaysDataType 2>/dev/null | grep -cE '^ {8}[^ ].*:$')
  if [[ "$n" =~ ^[0-9]+$ ]] && (( n > 0 )); then echo "$n"; else echo 1; fi
}
DISPLAYS=$(display_count)
RECHECK_EVERY=$(( 300 / INTERVAL ))
(( RECHECK_EVERY < 1 )) && RECHECK_EVERY=1

count=0
SLEEP_PID=""

finish() {
  [[ -n "$SLEEP_PID" ]] && kill "$SLEEP_PID" 2>/dev/null
  echo ""
  echo "Stopped. $count capture$( (( count == 1 )) || echo s ) saved in $OUTDIR"
  exit 0
}
trap finish INT TERM

# Sleep in the background and wait, so Ctrl+C is acted on at once rather than
# being held until the current sleep finishes.
nap() {
  sleep "$1" &
  SLEEP_PID=$!
  wait "$SLEEP_PID" 2>/dev/null
  SLEEP_PID=""
}

prune() {
  (( KEEP > 0 )) || return 0
  local total
  total=$(ls -t "$OUTDIR"/shot-*."$FORMAT" 2>/dev/null | wc -l)
  (( total > KEEP )) || return 0
  ls -t "$OUTDIR"/shot-*."$FORMAT" 2>/dev/null | tail -n +$(( KEEP + 1 )) \
    | while IFS= read -r f; do rm -f "$f"; done
}

echo "Capturing every ${INTERVAL}s -> $OUTDIR  (${DISPLAYS} display$( (( DISPLAYS == 1 )) || echo s ), $FORMAT)"
(( KEEP > 0 )) && echo "Keeping the newest $KEEP files."
echo "Press Ctrl+C to stop."

next_tick=$SECONDS

while true; do
  stamp=$(date +%Y-%m-%d_%H-%M-%S)

  # One filename per display; screencapture fills them in order.
  targets=()
  if (( DISPLAYS > 1 )); then
    for (( d = 1; d <= DISPLAYS; d++ )); do
      targets+=( "$OUTDIR/shot-${stamp}-display${d}.${FORMAT}" )
    done
  else
    targets=( "$OUTDIR/shot-${stamp}.${FORMAT}" )
  fi

  if screencapture -x -t "$FORMAT" "${targets[@]}" 2>/dev/null; then
    count=$(( count + 1 ))
    (( QUIET )) || echo "[$(date +%H:%M:%S)] $(basename "${targets[0]}")"
    prune
  else
    echo "[$(date +%H:%M:%S)] capture failed — grant Screen Recording permission to this app" >&2
  fi

  if (( count > 0 && count % RECHECK_EVERY == 0 )); then
    DISPLAYS=$(display_count)
  fi

  # Anchor on the tick, not on when the capture happened, so writing a large
  # PNG does not push every later screenshot further off schedule.
  next_tick=$(( next_tick + INTERVAL ))
  remain=$(( next_tick - SECONDS ))
  if (( remain <= 0 )); then
    next_tick=$SECONDS        # capture is slower than the interval; resync
  else
    nap "$remain"
  fi
done
