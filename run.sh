#!/bin/bash
# Container entrypoint: RUN_MODE selects the client (SRT -> HDMI) or the server (capture -> SRT).

case "${RUN_MODE:-client}" in
	client) exec /usr/local/bin/client.sh ;;
	server) exec /usr/local/bin/server.sh ;;
	*)
		echo "Unknown RUN_MODE: ${RUN_MODE} (expected client or server)"
		sleep 5
		exit 1
		;;
esac
