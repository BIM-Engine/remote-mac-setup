#!/bin/bash
# Mac Studio Setup launcher.
#   curl -fsSL <URL>/macstudio-setup.sh | bash
#   curl -fsSL <URL>/macstudio-setup.sh | bash -s -- --authkey tskey-auth-XXXX [--hostname mac-studio-us]
#   curl -fsSL <URL>/macstudio-setup.sh | TS_AUTHKEY=tskey-auth-XXXX bash
# curl does not set the quarantine flag, so Gatekeeper never shows "unidentified developer".
set -euo pipefail

PAYLOAD_URL="__PAYLOAD_URL__"
PAYLOAD_SHA256="__PAYLOAD_SHA256__"
APP_NAME="Mac Studio Setup.app"
DEST="$HOME/Applications"

# Wrapped in main so `curl | bash` reads the whole script before running anything.
main() {
  if [ "$(uname -m)" != "arm64" ]; then
    echo "This Mac is not Apple Silicon." >&2
    exit 1
  fi

  local args=("$@")
  if [ -n "${TS_AUTHKEY:-}" ]; then args+=(--authkey "$TS_AUTHKEY"); fi
  if [ -n "${TS_HOSTNAME:-}" ]; then args+=(--hostname "$TS_HOSTNAME"); fi

  local tmp
  tmp="$(mktemp -d)"
  trap "rm -rf '$tmp'" EXIT  # expand now: $tmp is local to main

  echo "Downloading Mac Studio Setup..."
  curl -fL --retry 3 --progress-bar -o "$tmp/payload.tgz" "$PAYLOAD_URL"
  if ! echo "$PAYLOAD_SHA256  $tmp/payload.tgz" | shasum -a 256 -c - >/dev/null 2>&1; then
    echo "The download is damaged. Run the command again." >&2
    exit 1
  fi

  mkdir -p "$DEST"
  pkill -x MacStudioSetup 2>/dev/null || true
  rm -rf "$DEST/$APP_NAME"
  tar -xzf "$tmp/payload.tgz" -C "$DEST"
  xattr -dr com.apple.quarantine "$DEST/$APP_NAME" 2>/dev/null || true

  if [ ${#args[@]} -gt 0 ]; then
    open -n "$DEST/$APP_NAME" --args "${args[@]}"
  else
    open -n "$DEST/$APP_NAME"
  fi
  echo "Mac Studio Setup is open. Follow the window; you can close Terminal."
}

main "$@"
