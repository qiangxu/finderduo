#!/usr/bin/env bash
# Pin FinderDuo to the Dock right next to Finder (leftmost among apps).
# Finder is a fixed Dock fixture and is not in persistent-apps, so inserting
# at index 0 of persistent-apps places FinderDuo immediately after it.
# Run AFTER installing FinderDuo.app into /Applications. Restarts the Dock.
set -euo pipefail

APP="${1:-/Applications/FinderDuo.app}"
PLIST="$HOME/Library/Preferences/com.apple.dock.plist"
PB=/usr/libexec/PlistBuddy

if [ ! -d "$APP" ]; then
  echo "Not found: $APP — install FinderDuo into /Applications first." >&2
  exit 1
fi

# Skip if already present.
if "$PB" -c "Print :persistent-apps" "$PLIST" 2>/dev/null | grep -q "FinderDuo.app"; then
  echo "FinderDuo is already in the Dock. Nothing to do."
  exit 0
fi

"$PB" -c "Add :persistent-apps:0 dict" "$PLIST"
"$PB" -c "Add :persistent-apps:0:tile-type string file-tile" "$PLIST"
"$PB" -c "Add :persistent-apps:0:tile-data dict" "$PLIST"
"$PB" -c "Add :persistent-apps:0:tile-data:file-type integer 41" "$PLIST"
"$PB" -c "Add :persistent-apps:0:tile-data:file-label string FinderDuo" "$PLIST"
"$PB" -c "Add :persistent-apps:0:tile-data:file-data dict" "$PLIST"
"$PB" -c "Add :persistent-apps:0:tile-data:file-data:_CFURLString string file://$APP/" "$PLIST"
"$PB" -c "Add :persistent-apps:0:tile-data:file-data:_CFURLStringType integer 15" "$PLIST"

killall Dock
echo "Pinned $APP next to Finder."
