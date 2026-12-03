# pitvtx

Send or receive a video + audio feed over [SRT](https://github.com/Haivision/srt) on a Raspberry Pi,
using GStreamer and the Pi's hardware H.264 codec.

* **client** (the main use): receive an SRT stream and play it on an HDMI port, hardware-decoded.
* **server**: capture video + audio, hardware-encode, and publish it as an SRT listener.

This replaces the original ffmpeg + OMXPlayer implementation, which no longer works on Raspberry Pi
OS Bullseye or later (OpenMAX was removed). The image is now a plain Debian Bookworm base with
GStreamer installed from packages: no source builds, and it is a fraction of the old size.

```
client:  srtsrc -> tsdemux -> h264parse -> v4l2h264dec -> kmssink          (HDMI video)
                           -> aacparse -> avdec_aac    -> alsasink          (HDMI audio)
server:  v4l2src -> v4l2h264enc -> h264parse -+-> mpegtsmux -> srtsink      (listener)
         alsasrc -> avenc_aac   -> aacparse  -+
```

## Requirements (Raspberry Pi 4)

* Raspberry Pi OS **Bookworm, 64-bit**, with Docker and the Compose plugin (`docker compose`).
* The **KMS display driver enabled**: `/boot/firmware/config.txt` must contain
  `dtoverlay=vc4-kms-v3d` (it is the stock default on a fresh Bookworm install, but a `config.txt`
  carried over from an old Buster setup may lack it). Without it there is no `/dev/dri` and nothing
  can be shown.
* **No desktop running on the Pi**, i.e. Raspberry Pi OS Lite or a console boot. KMS output needs to
  be the DRM master, which a desktop compositor holds. A login prompt on the screen is fine.
* A Pi 4 (or earlier) for hardware H.264 decode. **A Pi 5 has no H.264 hardware decoder**; it would
  decode in software.
* Remove `hdmi_enable_4kp60=1` from `config.txt` unless you really drive a 4K60 display. With the KMS
  driver on a Pi 4 it left the display pipeline hung (`vc4-drm ... flip_done timed out`, blank
  screen) on the setup this was developed on.

## Client

```
cp .env.example .env            # then set SVR_PASSPHRASE (10-79 characters)
docker compose -f pitvtx.compose.client up -d --build
docker logs -f pitvtx
```

The container restarts itself on failure and at boot (`restart: unless-stopped`; Docker starts at
boot). `pitvtx.service` is an alternative if you would rather have systemd manage it. Use one or the
other, not both. If the sender goes away the client keeps retrying, waiting `RETRY_SECONDS` and doubling the wait after each failed attempt up to `RETRY_MAX_SECONDS`. The container log is capped at 3 x 10 MB in the compose file (`logging:`), so a long outage cannot fill the SD card.

| Variable | Default | Meaning |
|---|---|---|
| `SVR_HOST` | (required) | SRT sender host name or IP |
| `SVR_VID_PORT` | `9006` | SRT port (UDP) |
| `SVR_PASSPHRASE` | none | Must match the sender. 10-79 characters. Empty = unencrypted |
| `SRT_LATENCY_MS` | `1000` | SRT latency in **milliseconds**; raise it for long or lossy paths. The effective value is the larger of the two ends. Measured at 12 Mbit/s over a 155 ms round trip: 500 ms dropped 37 packets in 90 s, 1000 ms and 1500 ms dropped none |
| `HDMI_PORT` | `0` | `0` = HDMI-A-1 (the socket nearest the power connector), `1` = HDMI-A-2. Also selects the audio card (`vc4hdmi0`/`vc4hdmi1`) |
| `HDMI_CONNECTOR_ID` | auto | DRM connector id, derived from `HDMI_PORT`; set only to override |
| `AUDIO_DEVICE` | `hdmi:CARD=vc4hdmi<HDMI_PORT>,DEV=0` | ALSA output device |
| `DEINTERLACE` | `0` | `1` = GStreamer software deinterlace. **Too slow for 1080i on a Pi 4** (measured 1-16 fps); see below |
| `DEINT_METHOD` | `greedyh` | GStreamer `deinterlace` method: `greedyh` (motion adaptive, keeps static detail sharp), `greedyl`, `tomsmocomp`, `linear` (cheapest, softer) |
| `DEINT_TFF` | `tff` | Field order of the source: `tff`, `bff` or `auto`. `auto` cannot work on the Pi decoder, which labels frames progressive |
| `DEINT_FIELDS` | `all` | `all` = one picture per field (1080i50 becomes 50 pictures/s), `top` = one per frame |
| `RETRY_SECONDS` | `2` | Wait before the first retry after the sender drops or a connection attempt fails |
| `RETRY_MAX_SECONDS` | `30` | Ceiling for the retry wait, which doubles after each consecutive failure (2, 4, 8, 16, 30, 30 ...). Reconnecting after a long outage can take up to this long |
| `RETRY_RESET_AFTER_SECONDS` | `30` | A pipeline that ran at least this long counts as connected and resets the wait to `RETRY_SECONDS` |
| `SVR_CTRL_PORT` | none | Legacy control port, see below |

### Interlaced sources (known limitation)

The Pi 4's hardware decoder returns interlaced pictures with both fields woven into one frame, and
labels them progressive. Shown as they are, motion has horizontal combing (confirmed with ffmpeg's
`idet` filter: decoded frames classify as TFF). There is currently **no good way to deinterlace on the
Pi 4B**. Everything below was measured on a Pi 4B, Bookworm, kernel 6.12.119, with a live 1080i25 stream:

| Approach | Result |
|---|---|
| GStreamer `deinterlace` (CPU), any method | 1-16 fps at 1080i (`greedyh` ~1.5 fps), frames dropped, captions wobble. The element has no fast ARM path. Left available as `DEINTERLACE=1` but **off by default**. |
| V4L2 image_fx block (`v4l2video18convert`, `/dev/video18`) | Runs at full rate but does **not** deinterlace through GStreamer; output is identical to input. |
| GPU `gldeinterlace` into `gldownload` then `kmssink` | Deinterlaces correctly but only ~5 fps (readback). |
| GPU `gldeinterlace` into `glimagesink` | 25 fps, deinterlaced, but the picture on the TV is **garbled** (the GL surface is scanned out in the wrong layout on this stack). |
| Interlaced HDMI output (`video=HDMI-A-1:1920x1080@50i`) so the display deinterlaces | The Pi 4 `vc4` HDMI driver logs a `WARNING` in `vc5_hdmi_set_timings` while setting the mode and the TV loses the signal (blank screen). Do not use. |

`kmssink` also cannot choose an interlaced display mode by itself; it keeps the current mode.

The practical fix is to **deinterlace at the sender** (or send progressive video), where CPU is plentiful,
and leave the Pi as a pure hardware-decode player. If you must deinterlace on a Pi, a Pi 5 or a
different approach (e.g. a small x86 box) is the realistic route.

### Legacy control port

The original design had the client ask the server, over a TCP control port, to start an SRT listener
on a given port with a one-off random passphrase. This is still supported: set `SVR_CTRL_PORT` on both
sides and leave `SVR_PASSPHRASE` empty. The client sends `PORT|PASSPHRASE` and then connects. Note the
original used the option name `password`, which SRT ignores, so those streams were never encrypted;
this version uses `passphrase`.

## Server

```
cp .env.example .env            # set SVR_PASSPHRASE
docker compose -f pitvtx.compose.server up -d --build
```

Settings: `SOURCE` (`v4l2` or `test` for a test pattern and tone), `VIDEO_DEVICE`, `AUDIO_DEVICE`,
`VIDEO_WIDTH`/`VIDEO_HEIGHT`/`VIDEO_FPS`, `VIDEO_BITRATE`, `AUDIO_BITRATE`, `AV_OFFSET_MS` (delays
the video against the audio; the old ffmpeg `-itsoffset 0.3`), `SRT_LATENCY_MS`.

The server needs a capture device whose output the Pi can encode (the pipeline converts to I420 for
the hardware encoder). The Pi 4 has a hardware H.264 *encoder*; the Pi 5 does not.

## Troubleshooting

* **Audio lags video after the sender restarts**: do not let `srtsrc` reconnect inside the running pipeline
  (`auto-reconnect`, default true). The restarted stream's timestamps leave audio ~0.5 s late. The client sets
  `auto-reconnect=false` so a drop ends the pipeline and a new one is started. A fresh pipeline is in sync.

* **Blank screen / `flip_done timed out` in `dmesg`**: see the requirements above (KMS overlay,
  `hdmi_enable_4kp60`, no desktop).
* **`modetest` or reading `/sys/class/drm/*/status` hangs**: the display driver is stuck; reboot.
  The container does not use either (it reads only `connector_id` from sysfs).
* **Stream plays but no sound**: check `HDMI_PORT` matches the socket in use, and `aplay -L`.
* **Only one viewer**: an SRT listener accepts one caller at a time. If something else is already
  connected the client keeps retrying.
* **No `/dev/dri` inside the container**: it is passed in the compose file; check the host has it.
* Run a one-off check of the pipeline on the host with the commands in `client.sh`.
