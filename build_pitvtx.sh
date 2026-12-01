#!/bin/bash
# Build the pitvtx image (GStreamer on Debian Bookworm; nothing is compiled).
cd "$(dirname "$0")" && docker build -t pitvtx:2.0.0 .
