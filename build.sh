#!/bin/bash
# Builds dist/MacStudioSetup.tar.gz (the app, with Tailscale inside) and dist/macstudio-setup.sh.
#   PAYLOAD_URL=https://host/MacStudioSetup.tar.gz ./build.sh
# Env: TS_VERSION (Tailscale tag, default below), PAYLOAD_URL (where you will upload the tarball).
set -euo pipefail
cd "$(dirname "$0")"

TS_VERSION="${TS_VERSION:-1.104.7}"
GO_VERSION="${GO_VERSION:-}"
PAYLOAD_URL="${PAYLOAD_URL:-https://github.com/BIM-Engine/remote-mac-setup/releases/latest/download/MacStudioSetup.tar.gz}"
MIN_MACOS=13.0

CACHE="$PWD/.cache"
OUT="$PWD/dist"
APP="$OUT/Mac Studio Setup.app"
TS_BIN="$CACHE/tailscale-$TS_VERSION"

# 1. Tailscale CLI + daemon from source (Homebrew's bottle only runs on the newest macOS).
if [ ! -x "$TS_BIN/tailscaled" ]; then
  if command -v go >/dev/null 2>&1; then
    GO=go
  else
    [ -n "$GO_VERSION" ] || GO_VERSION="$(curl -fsSL 'https://go.dev/VERSION?m=text' | head -1)"
    if [ ! -x "$CACHE/go/bin/go" ]; then
      echo "Downloading $GO_VERSION (build only, stays in .cache)..."
      mkdir -p "$CACHE"
      curl -fsSL "https://go.dev/dl/$GO_VERSION.darwin-arm64.tar.gz" | tar xz -C "$CACHE"
    fi
    GO="$CACHE/go/bin/go"
  fi
  echo "Building Tailscale v$TS_VERSION..."
  mkdir -p "$TS_BIN"
  stamp="-X tailscale.com/version.longStamp=$TS_VERSION -X tailscale.com/version.shortStamp=$TS_VERSION"
  GOOS=darwin GOARCH=arm64 CGO_ENABLED=1 MACOSX_DEPLOYMENT_TARGET=$MIN_MACOS \
  GOPATH="$CACHE/gopath" GOCACHE="$CACHE/gocache" GOTOOLCHAIN=local GOFLAGS=-modcacherw \
  GOBIN="$TS_BIN" "$GO" install -ldflags="-s -w $stamp" \
    "tailscale.com/cmd/tailscale@v$TS_VERSION" "tailscale.com/cmd/tailscaled@v$TS_VERSION"
fi

# 2. App bundle.
rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -parse-as-library -target "arm64-apple-macos$MIN_MACOS" \
  -o "$APP/Contents/MacOS/MacStudioSetup" Sources/SetupAssistant.swift
cp Resources/helper.sh "$APP/Contents/Resources/helper.sh"
cp "$TS_BIN/tailscale" "$TS_BIN/tailscaled" "$APP/Contents/Resources/"
chmod 755 "$APP/Contents/Resources/"*

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>MacStudioSetup</string>
  <key>CFBundleIdentifier</key><string>com.remote-setup.macstudio</string>
  <key>CFBundleName</key><string>Mac Studio Setup</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# Ad-hoc signature: required on Apple Silicon; no Developer ID needed because curl adds no quarantine.
codesign --force -s - "$APP/Contents/Resources/tailscale" "$APP/Contents/Resources/tailscaled"
codesign --force -s - "$APP"
codesign --verify --deep --strict "$APP"

# 3. Tarball + launcher with the checksum pinned.
tar -czf "$OUT/MacStudioSetup.tar.gz" -C "$OUT" "Mac Studio Setup.app"
sha="$(shasum -a 256 "$OUT/MacStudioSetup.tar.gz" | awk '{print $1}')"
sed -e "s|__PAYLOAD_URL__|$PAYLOAD_URL|" -e "s|__PAYLOAD_SHA256__|$sha|" \
  launcher.template.sh > "$OUT/macstudio-setup.sh"
chmod 755 "$OUT/macstudio-setup.sh"

echo
echo "Built:"
echo "  $OUT/MacStudioSetup.tar.gz  (sha256 $sha)"
echo "  $OUT/macstudio-setup.sh     (expects the tarball at $PAYLOAD_URL)"
