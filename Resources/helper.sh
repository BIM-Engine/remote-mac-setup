#!/bin/bash
# Runs as root, launched by the app through the macOS password dialog.
#   helper.sh power
#   helper.sh tailscale <resources-dir> <auth-key-file> [hostname]
set -euo pipefail
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin

PLIST=/Library/LaunchDaemons/com.tailscale.tailscaled.plist

case "${1:-}" in
  power)
    pmset -a sleep 0 disksleep 0 autorestart 1 womp 1
    echo "Power settings applied."
    ;;

  tailscale)
    res="$2"; keyfile="$3"; host="${4:-}"
    trap 'rm -f "$keyfile"' EXIT

    if [ -d /Applications/Tailscale.app ] && [ ! -f "$PLIST" ]; then
      echo "The Tailscale app is already installed. Quit it, move it to the Trash, then try again." >&2
      exit 3
    fi

    install -d -m 0755 /usr/local/bin
    install -m 0755 "$res/tailscale" /usr/local/bin/tailscale

    # Pre-login LaunchDaemon: copies tailscaled to /usr/local/bin and loads it.
    if ! launchctl print system/com.tailscale.tailscaled >/dev/null 2>&1; then
      "$res/tailscaled" install-system-daemon
    fi

    for _ in $(seq 1 30); do
      [ -S /var/run/tailscaled.socket ] && break
      sleep 1
    done

    args=(up --reset --auth-key="file:$keyfile" --timeout=90s)
    [ -n "$host" ] && args+=(--hostname="$host")
    tailscale "${args[@]}"
    tailscale ip -4
    ;;

  *)
    echo "usage: helper.sh power | tailscale <res> <keyfile> [hostname]" >&2
    exit 64
    ;;
esac
