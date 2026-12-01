# pitvtx: SRT <-> HDMI/capture using GStreamer on Raspberry Pi OS Bookworm (arm64).
# Everything comes from Debian packages; nothing is compiled. Build on the Pi:
#   docker build -t pitvtx:2.0.0 .
FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
        gstreamer1.0-tools \
        gstreamer1.0-plugins-base \
        gstreamer1.0-plugins-good \
        gstreamer1.0-plugins-bad \
        gstreamer1.0-libav \
        gstreamer1.0-alsa \
        netcat-openbsd \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Non-root user. The host devices are made accessible with group_add in the compose file.
RUN useradd -m -u 1000 -s /bin/bash pitvtx

COPY run.sh client.sh server.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/run.sh /usr/local/bin/client.sh /usr/local/bin/server.sh

USER pitvtx
# Build the GStreamer plugin registry now so the first start isn't slow.
RUN gst-inspect-1.0 > /dev/null 2>&1 || true

ENV RUN_MODE=client
ENTRYPOINT ["/usr/local/bin/run.sh"]
