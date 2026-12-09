#!/usr/bin/env bash
# Wraps an unsigned .app into an .ipa, ad-hoc signed with the app's entitlements so
# Sideloadly carries them over when it re-signs with your Apple ID.
set -euo pipefail

APP="$1"
OUT="$2"
WORK=$(mktemp -d)

mkdir -p "$WORK/Payload"
cp -R "$APP" "$WORK/Payload/"
APP_COPY="$WORK/Payload/$(basename "$APP")"

cat > "$WORK/entitlements.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>com.apple.developer.networking.HotspotConfiguration</key>
  <true/>
  <key>com.apple.developer.networking.wifi-info</key>
  <true/>
</dict>
</plist>
EOF

# Sign embedded frameworks first, then the app.
if [ -d "$APP_COPY/Frameworks" ]; then
  find "$APP_COPY/Frameworks" -maxdepth 1 \( -name "*.framework" -o -name "*.dylib" \) -print0 |
    xargs -0 -I{} codesign --force --sign - {}
fi
codesign --force --sign - --entitlements "$WORK/entitlements.plist" "$APP_COPY"
codesign -d --entitlements - "$APP_COPY" || true

(cd "$WORK" && zip -qry ipa.zip Payload)
mv "$WORK/ipa.zip" "$OUT"
echo "Wrote $OUT ($(du -h "$OUT" | cut -f1))"
