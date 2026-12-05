#!/bin/sh
# Session B of docs/BRIEF-tts-stt-latency.md: is the variable latency the
# provider's or ours?
#
# It drives the daemon's own /stt/transcribe route (the real relay path, token
# and key injection included) and then, for the same wav, a raw curl straight to
# the same provider endpoint with -4. The daemon leg's time comes from its own
# journal line (ttfb=), so the two columns are the same measurement made on
# either side of the daemon.
#
#   ./docs/probe-voice-latency.sh [-n RUNS] [-g GAP_SECONDS]
#
# Needs: curl, journalctl. jq OR python3 (only to read the provider key for the
# curl control). Nothing is installed, no file outside $TMPDIR is written, and
# the key is never printed.
set -u

RUNS=10
GAP=10
DATA="${ESPER_DATA:-${XDG_STATE_HOME:-$HOME/.local/state}/noctalia/plugins/data/nikitapz/esper}"
UNIT="${ESPER_UNIT:-esperd}"
URL="${ESPER_STT_URL:-https://api.mistral.ai/v1/audio/transcriptions}"
MODEL="${ESPER_STT_MODEL:-voxtral-small-transcribe-3-0}"
WAV="${ESPER_STT_WAV:-}"

while [ $# -gt 0 ]; do
  case "$1" in
    -n) RUNS=$2; shift 2 ;;
    -g) GAP=$2; shift 2 ;;
    -w) WAV=$2; shift 2 ;;
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

die() { echo "probe: $*" >&2; exit 1; }
say() { echo "probe: $*"; }

DAEMON_DIR="$DATA/daemon"
[ -d "$DAEMON_DIR" ] || die "no daemon dir at $DAEMON_DIR (set ESPER_DATA=<plugin data dir>)"
[ -r "$DAEMON_DIR/port.txt" ] || die "cannot read $DAEMON_DIR/port.txt - is the daemon running?"
[ -r "$DAEMON_DIR/token.txt" ] || die "cannot read $DAEMON_DIR/token.txt"

PORT=$(tr -d '[:space:]' < "$DAEMON_DIR/port.txt")
TOKEN=$(tr -d '[:space:]' < "$DAEMON_DIR/token.txt")
case "$PORT" in ''|*[!0-9]*) die "port.txt does not hold a port number" ;; esac
[ -n "$TOKEN" ] || die "token.txt is empty"

# The wav must live INSIDE the plugin data dir (the daemon refuses anything else).
# Preference order exists so this probe never needs a human to speak: the plugin
# tapes every push-to-talk turn as voicetape/u-<ms>.wav, and when nothing has been
# recorded a synthesized tone measures the same thing - content is irrelevant to
# latency, only a comparable payload is.
WAV_SRC=""
if [ -n "$WAV" ]; then
  WAV_SRC="from -w/ESPER_STT_WAV"
else
  for cand in "$DATA/voice-in.wav" "$DATA/voice-in-gain.wav"; do
    if [ -f "$cand" ]; then WAV=$cand; WAV_SRC="the last push-to-talk upload"; break; fi
  done
fi
if [ -z "$WAV" ] && [ -d "$DATA/voicetape" ]; then
  for pat in 'u-*.wav' '*.wav'; do
    cand=$(ls -1t "$DATA/voicetape"/$pat 2>/dev/null | head -1)
    if [ -n "$cand" ]; then WAV=$cand; WAV_SRC="a taped utterance (voicetape/)"; break; fi
  done
fi
if [ -z "$WAV" ]; then
  if command -v ffmpeg >/dev/null 2>&1; then
    WAV="$DATA/probe.wav"
    if ffmpeg -nostdin -loglevel error -y -f lavfi -i 'sine=frequency=440:duration=3' \
      -ar 16000 -ac 1 -c:a pcm_s16le "$WAV" >/dev/null 2>&1; then
      WAV_SRC="synthesized 3 s tone (content is irrelevant to latency)"
    else
      WAV=""
    fi
  fi
fi
if [ -z "$WAV" ]; then
  die "no wav found and no ffmpeg to make one. Either record 3 s:
  pw-record --rate 48000 --channels 1 --format s16 $DATA/probe.wav    # Ctrl-C after ~3 s
  arecord -f S16_LE -r 16000 -c 1 -d 3 $DATA/probe.wav                # if that is what you have
or point the probe at any speech wav inside $DATA:  -w <file.wav>"
fi
[ -f "$WAV" ] || die "wav not found: $WAV"
WAV_BYTES=$(wc -c < "$WAV" | tr -d '[:space:]')
# a header-less or truncated file would make the provider answer 4xx and the
# measurement meaningless, so fail loudly instead of reporting a clean number
[ "$(dd if="$WAV" bs=1 count=4 2>/dev/null)" = "RIFF" ] || die "$WAV is not a RIFF wav"

# host the way the daemon sees it: scheme and path stripped, port stripped too
# (reqwest's host_str does not carry the port, so keys.json is keyed without it)
HOST=$(printf '%s' "$URL" | sed 's|^[A-Za-z][A-Za-z0-9+.-]*://||; s|/.*||')
case "$HOST" in
  \[*\]) : ;; # bracketed IPv6 literal: keep it whole
  *:*)
    port_tail=${HOST##*:}
    case "$port_tail" in ''|*[!0-9]*) : ;; *) HOST=${HOST%:*} ;; esac
    ;;
esac
SHIPPED=$(sed -n '1p' "$(dirname "$0")/../esper/daemon/bin/version.txt" 2>/dev/null | tr -d '[:space:]')

say "data      $DATA"
say "provider  $HOST  model=$MODEL"
say "wav       $WAV ($WAV_BYTES bytes, $WAV_SRC)"
say "reruns    $RUNS, gap ${GAP}s, unit $UNIT"
if [ -n "$SHIPPED" ]; then say "shipped   daemon $SHIPPED (from bin/version.txt)"; fi

json_field() { # $1=file $2=host $3=field -> value or empty
  if command -v jq >/dev/null 2>&1; then
    jq -r --arg h "$2" --arg f "$3" '.[$h][$f] // empty' "$1" 2>/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    python3 -B -c 'import json,sys;d=json.load(open(sys.argv[1]));print((d.get(sys.argv[2]) or {}).get(sys.argv[3]) or "")' "$1" "$2" "$3" 2>/dev/null
  fi
}

KEY=""
SCHEME=""
if [ -r "$DAEMON_DIR/keys.json" ]; then
  KEY=$(json_field "$DAEMON_DIR/keys.json" "$HOST" key)
  SCHEME=$(json_field "$DAEMON_DIR/keys.json" "$HOST" scheme)
fi
if [ -z "$KEY" ]; then
  say "WARNING no key for $HOST in keys.json - the daemon leg still runs (it injects the"
  say "        key itself); the curl control is SKIPPED, so the two sides cannot be split."
elif [ "$SCHEME" != "bearer" ]; then
  say "WARNING keys.json scheme for $HOST is '$SCHEME', not bearer - skipping the curl control"
  KEY=""
fi

# count + last line, not "did the text change": two runs can print a byte-identical
# line (same ttfb), and a text comparison then waits out the whole budget
journal_count() {
  journalctl --user -u "$UNIT" -o cat -n 400 2>/dev/null \
    | grep -ce 'stt transcribe .* -> ' || true
}

journal_last() {
  journalctl --user -u "$UNIT" -o cat -n 400 2>/dev/null \
    | grep -e 'stt transcribe .* -> ' | tail -1
}

ttfb_of() { # $1 = a "stt transcribe ..." line -> the ttfb milliseconds, or empty
  printf '%s' "$1" | sed -n 's/.* ttfb=\([0-9][0-9]*\) ms.*/\1/p'
}

daemon_leg() { # prints "http=NNN status=NNN"
  body=$(printf '{"url":"%s","model":"%s","language":"","wav":"%s"}' "$URL" "$MODEL" "$WAV")
  out=$(curl -s -m 120 -w '\n%{http_code}' \
    -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
    -d "$body" "http://127.0.0.1:$PORT/stt/transcribe")
  code=$(printf '%s' "$out" | tail -1)
  reply=$(printf '%s' "$out" | sed '$d')
  inner=$(printf '%s' "$reply" | sed -n 's/.*"status":\([0-9][0-9]*\).*/\1/p')
  printf 'http=%s status=%s' "${code:-0}" "${inner:-0}"
}

control_leg() { # prints milliseconds to first byte, or empty
  [ -n "$KEY" ] || return 0
  t=$(curl -4 -s -m 120 -o /dev/null \
    -w '%{time_starttransfer}' \
    -H "Authorization: Bearer $KEY" \
    -F "model=$MODEL" -F "file=@$WAV" "$URL")
  [ -n "$t" ] || return 0
  awk -v t="$t" 'BEGIN{printf "%d", t*1000}'
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/esper-probe.XXXXXX") || die "cannot make a temp dir"
D_MS="$TMP/daemon.ms"
C_MS="$TMP/curl.ms"
: > "$D_MS"; : > "$C_MS"
FAILED=0

i=1
while [ "$i" -le "$RUNS" ]; do
  before=$(journal_count)
  legs=$(daemon_leg)
  waited=0
  while [ "$(journal_count)" -le "$before" ] && [ "$waited" -lt 150 ]; do
    sleep 0.2
    waited=$((waited + 1))
  done
  d=$(ttfb_of "$(journal_last)")

  sleep "$GAP"
  c=$(control_leg)
  sleep "$GAP"

  case "$legs" in
    *'status=2'*) : ;;
    *) FAILED=$((FAILED + 1)) ;;
  esac
  [ -n "$d" ] && printf '%s\n' "$d" >> "$D_MS"
  [ -n "$c" ] && printf '%s\n' "$c" >> "$C_MS"

  printf '%2d  %-16s  daemon_ttfb=%-7s curl_ttfb=%s\n' \
    "$i" "$legs" "${d:--}" "${c:--}"
  i=$((i + 1))
done

stats() { # $1 = file -> "min median max count" (ms), "-" when empty
  sort -n "$1" | awk '
    {a[NR] = $1; if (NR == 1) min = $1; max = $1}
    END {
      if (NR == 0) { print "- - - 0"; exit }
      med = (NR % 2) ? a[(NR + 1) / 2] : int((a[NR / 2] + a[NR / 2 + 1]) / 2)
      printf "%d %d %d %d\n", min, med, max, NR
    }'
}

echo
set -- $(stats "$D_MS")
DMIN=$1; DMED=$2; DMAX=$3; DN=$4
set -- $(stats "$C_MS")
CMIN=$1; CMED=$2; CMAX=$3; CN=$4

echo "daemon ttfb (journal)   min=${DMIN} median=${DMED} max=${DMAX} n=${DN}"
echo "curl -4 first byte      min=${CMIN} median=${CMED} max=${CMAX} n=${CN}"
[ "$FAILED" -gt 0 ] && echo "daemon leg returned a non-2xx provider status in $FAILED run(s):"
[ "$FAILED" -gt 0 ] && echo "  the timing above still stands (headers arrived), but read the body - a 4xx on a"
[ "$FAILED" -gt 0 ] && echo "  synthesized tone usually means the provider rejected non-speech; prefer a real wav."
echo

verdict() {
  if [ "$DN" -lt 5 ]; then
    echo "VERDICT: not enough daemon samples (n=$DN) - re-run before concluding anything"
    return
  fi
  dspread=$((DMAX - DMIN))
  if [ "$CN" -lt 5 ]; then
    echo "VERDICT: NO CONTROL DATA (daemon n=$DN, spread ${dspread} ms). The daemon leg was"
    echo "         measured but nothing here splits provider from daemon - the curl control did"
    echo "         not run (no bearer key for this host). Fix that and re-run; do NOT read this"
    echo "         as daemon-side."
    return
  fi
  cspread=$((CMAX - CMIN))
  if [ "$cspread" -ge 3000 ]; then
    echo "VERDICT: PROVIDER-SIDE (curl spread ${cspread} ms). Session B is DONE: record the"
    echo "         numbers and stop looking in the daemon. Next: accept it, or shorten the STT"
    echo "         budget and show an honest spinner."
  elif [ "$dspread" -ge 3000 ]; then
    echo "VERDICT: DAEMON-SIDE (daemon spread ${dspread} ms vs curl ${cspread} ms). Next session:"
    echo "         C - one-off build with .pool_max_idle_per_host(0), same protocol."
  elif [ "$dspread" -lt 1000 ]; then
    echo "VERDICT: flat (daemon spread ${dspread} ms). The 12 s did not reproduce on this path:"
    echo "         the delay lives OUTSIDE /stt/transcribe - go to Session E (the rec/stop"
    echo "         pre-chain) and Session F (plugin queueing), using a real push-to-talk turn."
  else
    echo "VERDICT: inconclusive (daemon spread ${dspread} ms, curl ${cspread} ms). Repeat with -n 20."
  fi
}
verdict
echo
echo "paste this whole block back, plus: ip -br addr; ip route; dig +short AAAA $HOST"
rm -rf "$TMP"
