#!/bin/bash
# pitvtx client: receive an SRT stream and play it on the Pi's HDMI output, using the Pi's
# hardware H.264 decoder (V4L2) via GStreamer. Replaces srt-live-transmit | fifo | omxplayer.
# Settings are environment variables; see README.md.

set -u
set -f    # no globbing: the SRT URI contains '?'

log() { echo "[pitvtx-client] $(date '+%F %T') $*"; }

urlencode() {
	local LC_ALL=C s=$1 i c out=''
	for ((i = 0; i < ${#s}; i++)); do
		c=${s:i:1}
		case $c in
			[a-zA-Z0-9.~_-]) out+=$c ;;
			*) out+=$(printf '%%%02X' "'$c") ;;
		esac
	done
	printf '%s' "$out"
}

HOST=${SVR_HOST:-}
PORT=${SVR_VID_PORT:-9006}
CTRL=${SVR_CTRL_PORT:-}                  # optional legacy control port (see README)
PASSPHRASE=${SVR_PASSPHRASE:-}
LATENCY=${SRT_LATENCY_MS:-1000}          # SRT latency in milliseconds (1000: 500 dropped packets at 12 Mbit/s over 155 ms RTT)
HDMI_PORT=${HDMI_PORT:-0}                # 0 = HDMI-A-1 (nearest the power socket), 1 = HDMI-A-2
CONNECTOR_ID=${HDMI_CONNECTOR_ID:-}      # normally left empty: derived from HDMI_PORT
AUDIO_DEVICE=${AUDIO_DEVICE:-hdmi:CARD=vc4hdmi${HDMI_PORT},DEV=0}
DEINTERLACE=${DEINTERLACE:-0}            # 1 = software deinterlace. SLOW: ~1-16 fps at 1080i on a Pi 4 (see README)
DEINT_METHOD=${DEINT_METHOD:-greedyh}    # greedyh (motion adaptive, sharp), greedyl, tomsmocomp, linear, ...
DEINT_TFF=${DEINT_TFF:-tff}              # field order: tff, bff or auto (auto cannot detect it on this decoder)
DEINT_FIELDS=${DEINT_FIELDS:-all}        # all = one picture per field (50/s from 1080i50), top = one per frame (25/s)
# Retry timing. While the sender is down the client keeps trying, doubling the wait after each failed
# attempt (RETRY_SECONDS, then x2, x2 ... up to RETRY_MAX_SECONDS) so an outage of hours or days writes a few
# log lines a minute instead of hundreds. A pipeline that ran for RETRY_RESET_AFTER_SECONDS or more counts as
# a working connection and the wait goes back to RETRY_SECONDS.
RETRY=${RETRY_SECONDS:-2}
RETRY_MAX=${RETRY_MAX_SECONDS:-30}
RETRY_RESET=${RETRY_RESET_AFTER_SECONDS:-30}

if [ -z "$HOST" ]; then log "SVR_HOST is required"; exit 2; fi
for v in RETRY_SECONDS RETRY_MAX_SECONDS RETRY_RESET_AFTER_SECONDS; do
	case ${!v:-0} in *[!0-9]*) log "${v} must be a whole number of seconds (got '${!v}')"; exit 2 ;; esac
done
[ "$RETRY" -ge 1 ] || RETRY=1
[ "$RETRY_MAX" -ge "$RETRY" ] || RETRY_MAX=$RETRY
if [ -n "$PASSPHRASE" ] && { [ ${#PASSPHRASE} -lt 10 ] || [ ${#PASSPHRASE} -gt 79 ]; }; then
	log "SVR_PASSPHRASE must be 10..79 characters (an SRT requirement)"; exit 2
fi

# Work out the DRM connector id for the chosen HDMI port from sysfs. (Reading connector_id does
# not probe the display, unlike reading 'status'.)
if [ -z "$CONNECTOR_ID" ]; then
	d=$(find /sys/class/drm -maxdepth 1 -name "card*-HDMI-A-$((HDMI_PORT + 1))" 2>/dev/null | head -1)
	[ -n "$d" ] && [ -r "$d/connector_id" ] && CONNECTOR_ID=$(cat "$d/connector_id")
fi
[ -n "$CONNECTOR_ID" ] || log "no connector id found for HDMI port ${HDMI_PORT}; kmssink will pick one itself"

SINK=(kmssink driver-name=vc4 sync=true)
[ -n "$CONNECTOR_ID" ] && SINK+=("connector-id=${CONNECTOR_ID}")

DEINT=()
[ "$DEINTERLACE" = "1" ] && DEINT=(deinterlace mode=interlaced "method=${DEINT_METHOD}" "tff=${DEINT_TFF}" "fields=${DEINT_FIELDS}" '!')

child=0
stop() {
	log "stopping"
	[ "$child" -gt 0 ] && kill "$child" 2>/dev/null
	exit 0
}
trap stop TERM INT

# Wait before the next attempt, then lengthen the wait for the attempt after that.
delay=$RETRY
retry_wait() {
	log "$1; retrying in ${delay}s"
	sleep "$delay" & child=$!; wait $child; child=0
	delay=$((delay * 2))
	[ "$delay" -le "$RETRY_MAX" ] || delay=$RETRY_MAX
}

log "receiving srt://${HOST}:${PORT} (latency ${LATENCY} ms) -> HDMI port ${HDMI_PORT}, connector ${CONNECTOR_ID:-auto}, audio ${AUDIO_DEVICE}"

while true; do
	pass=$PASSPHRASE
	if [ -n "$CTRL" ] && [ -z "$pass" ]; then
		# Legacy handshake: ask the server (over a TCP control port) to start an SRT listener on
		# PORT protected by a one-off random passphrase.
		pass=$(head -c 24 /dev/urandom | md5sum | cut -c1-16)
		if ! echo "${PORT}|${pass}" | nc -q 1 -w 5 "$HOST" "$CTRL" >/dev/null 2>&1; then
			retry_wait "control connection to ${HOST}:${CTRL} failed"
			continue
		fi
		sleep 1
	fi

	uri="srt://${HOST}:${PORT}?latency=${LATENCY}"
	[ -n "$pass" ] && uri+="&passphrase=$(urlencode "$pass")"

	# auto-reconnect=false: if the sender drops, fail and let this loop start a brand-new pipeline. srtsrc's own
	# reconnect keeps the old pipeline running, and the restarted stream's timestamps then leave audio about
	# half a second behind video (measured). A fresh pipeline is always in sync.
	cmd=(gst-launch-1.0 -e srtsrc "uri=${uri}" auto-reconnect=false '!' queue '!' tsdemux name=d
		d. '!' queue '!' h264parse '!' v4l2h264dec '!' "${DEINT[@]}" "${SINK[@]}"
		d. '!' queue '!' aacparse '!' avdec_aac '!' audioconvert '!' audioresample '!' alsasink "device=${AUDIO_DEVICE}")

	log "starting pipeline"
	started=$SECONDS
	"${cmd[@]}" &
	child=$!
	wait $child
	rc=$?
	child=0
	ran=$((SECONDS - started))
	[ "$ran" -lt "$RETRY_RESET" ] || delay=$RETRY    # it was really connected: start the backoff again
	retry_wait "pipeline exited after ${ran}s (rc=${rc})"
done
