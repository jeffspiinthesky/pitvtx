#!/bin/bash
# pitvtx server: capture video + audio, encode (hardware H.264 on the Pi 4) and publish it as an
# SRT listener, using GStreamer. Replaces the old ffmpeg + h264_omx pipeline.
# Settings are environment variables; see README.md.

set -u
set -f

log() { echo "[pitvtx-server] $(date '+%F %T') $*"; }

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

CTRL=${SVR_CTRL_PORT:-}                  # optional legacy control port (see README)
PORT=${SVR_VID_PORT:-9006}               # used when no control port is set
PASSPHRASE=${SVR_PASSPHRASE:-}
LATENCY=${SRT_LATENCY_MS:-500}
SOURCE=${SOURCE:-v4l2}                   # v4l2 = capture hardware, test = test pattern + tone
VIDEO_DEVICE=${VIDEO_DEVICE:-video0}
AUDIO_DEVICE=${AUDIO_DEVICE:-hw:3,0}
VIDEO_WIDTH=${VIDEO_WIDTH:-1280}
VIDEO_HEIGHT=${VIDEO_HEIGHT:-720}
VIDEO_FPS=${VIDEO_FPS:-60}
VIDEO_BITRATE=${VIDEO_BITRATE:-6000000}  # bits per second
AUDIO_BITRATE=${AUDIO_BITRATE:-128000}
AV_OFFSET_MS=${AV_OFFSET_MS:-300}        # delay video relative to audio (the old -itsoffset 0.3)
RETRY=${RETRY_SECONDS:-1}

if [ -n "$PASSPHRASE" ] && { [ ${#PASSPHRASE} -lt 10 ] || [ ${#PASSPHRASE} -gt 79 ]; }; then
	log "SVR_PASSPHRASE must be 10..79 characters (an SRT requirement)"; exit 2
fi
if [ -z "$CTRL" ] && [ -z "$PASSPHRASE" ]; then
	log "warning: no SVR_CTRL_PORT and no SVR_PASSPHRASE: the stream will not be encrypted"
fi

child=0
stop() {
	log "stopping"
	[ "$child" -gt 0 ] && kill "$child" 2>/dev/null
	exit 0
}
trap stop TERM INT

run_pipeline() {
	local port=$1 pass=$2 uri
	uri="srt://:${port}?mode=listener&latency=${LATENCY}"
	[ -n "$pass" ] && uri+="&passphrase=$(urlencode "$pass")"

	local vsrc asrc
	if [ "$SOURCE" = "test" ]; then
		vsrc=(videotestsrc is-live=true pattern=ball '!' "video/x-raw,width=${VIDEO_WIDTH},height=${VIDEO_HEIGHT},framerate=${VIDEO_FPS}/1")
		asrc=(audiotestsrc is-live=true wave=ticks)
	else
		vsrc=(v4l2src "device=/dev/${VIDEO_DEVICE}" '!' "video/x-raw,width=${VIDEO_WIDTH},height=${VIDEO_HEIGHT},framerate=${VIDEO_FPS}/1")
		asrc=(alsasrc "device=${AUDIO_DEVICE}")
	fi

	# repeat_sequence_header puts SPS/PPS on every keyframe so a viewer can join mid-stream;
	# the I-frame period is ~2 s.
	local gop=$((VIDEO_FPS * 2))
	local cmd=(gst-launch-1.0 -e
		"${vsrc[@]}" '!' videoconvert '!' video/x-raw,format=I420 '!'
			identity "ts-offset=$((AV_OFFSET_MS * 1000000))" '!'
			v4l2h264enc "extra-controls=controls,repeat_sequence_header=1,video_bitrate=${VIDEO_BITRATE},h264_i_frame_period=${gop}" '!'
			'video/x-h264,level=(string)4' '!' h264parse '!' queue '!' mux.
		"${asrc[@]}" '!' audioconvert '!' audioresample '!' 'audio/x-raw,rate=48000,channels=2' '!'
			avenc_aac "bitrate=${AUDIO_BITRATE}" '!' aacparse '!' queue '!' mux.
		mpegtsmux name=mux alignment=7 '!' srtsink "uri=${uri}")

	log "starting pipeline: SRT listener on UDP ${port}, source ${SOURCE}"
	"${cmd[@]}" &
	child=$!
	wait $child
	local rc=$?
	child=0
	return $rc
}

while true; do
	if [ -n "$CTRL" ]; then
		# Legacy handshake: wait for a client to send "port|passphrase" on the control port.
		log "waiting for a control connection on TCP ${CTRL}"
		nc -l "$CTRL" > /tmp/ctrl.$$ & child=$!; wait $child; child=0
		req=$(head -1 /tmp/ctrl.$$ 2>/dev/null); rm -f /tmp/ctrl.$$
		log "control request received (port ${req%%|*})"
		port=${req%%|*}; pass=${req#*|}
		case $port in ''|*[!0-9]*) log "bad control request; ignoring"; sleep "$RETRY"; continue ;; esac
		run_pipeline "$port" "$pass"
	else
		run_pipeline "$PORT" "$PASSPHRASE"
	fi
	log "pipeline exited (rc=$?); restarting in ${RETRY}s"
	sleep "$RETRY" & child=$!; wait $child; child=0
done
