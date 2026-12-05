#!/bin/bash
# Builds ~/Applications/Claude Slash.app, the macOS handler of ccslash:// links,
# and registers it. Rerun after moving this folder (the app calls the handler
# script by absolute path).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
app="$HOME/Applications/Claude Slash.app"
chmod +x "$here/ccslash-handler.sh"

src=$(mktemp -t ccslash).applescript
cat > "$src" <<EOF
on open location theURL
	do shell script quoted form of "$here/ccslash-handler.sh" & " " & quoted form of theURL & " >/dev/null 2>&1 &"
end open location
EOF
rm -rf "$app"
osacompile -o "$app" "$src"
rm -f "$src"

plist="$app/Contents/Info.plist"
pb() { /usr/libexec/PlistBuddy -c "$1" "$plist" >/dev/null 2>&1; }
pb "Set :CFBundleIdentifier local.claude-statusline.ccslash" \
  || pb "Add :CFBundleIdentifier string local.claude-statusline.ccslash"
pb "Add :LSBackgroundOnly bool true" || pb "Set :LSBackgroundOnly true"
pb "Delete :CFBundleURLTypes" || true
pb "Add :CFBundleURLTypes array"
pb "Add :CFBundleURLTypes:0 dict"
pb "Add :CFBundleURLTypes:0:CFBundleURLName string ccslash"
pb "Add :CFBundleURLTypes:0:CFBundleURLSchemes array"
pb "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string ccslash"
codesign --force --sign - "$app" >/dev/null 2>&1 || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
echo "installed: $app"
