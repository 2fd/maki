#!/bin/bash
# Builds a signed app bundle.
#
#   scripts/build-app.sh prod      → dist/prod/Maki.app
#   scripts/build-app.sh nightly   → dist/nightly/Maki Nightly.app
#
# The Keychain lets the app read its own item without asking only while its signature stays recognisable between
# builds, which needs an Apple-issued certificate. A free one is enough: Xcode > Settings > Accounts > Manage
# Certificates > + > Apple Development. Without one the build stops, unless --adhoc accepts being asked for the
# macOS password after every rebuild.
#
#   --adhoc             sign without a certificate
#   CODESIGN_IDENTITY   certificate name or hash. Without it, one of the team that signed the app in /Applications or dist, or of the
#                       only team there is; with several teams the build stops and lists them. Developer ID Application goes first.
#   CODESIGN_TEAM       team to sign with, for whoever has certificates of several. It wins over the team of the app that is there.
#   BUILDER             swiftpm (default) or swiftc (scripts/dev.sh, for sandboxes where SwiftPM cannot run)
set -euo pipefail
cd "$(dirname "$0")/.."
usage() { sed -n '2,16p' "$0"; exit 2; }
fail()  { echo "error: $*" >&2; exit 1; }
. scripts/signing.sh

CHANNEL=""; ADHOC=0
for arg in "$@"; do
  case "$arg" in prod|nightly) CHANNEL="$arg" ;; --adhoc) ADHOC=1 ;; *) usage ;; esac
done
# Must match AppIdentity; checked against the built CLI below.
case "$CHANNEL" in
  prod)    NAME="Maki";         BUNDLE_ID="dev.frami.maki";         CLI="makisql" ;;
  nightly) NAME="Maki Nightly"; BUNDLE_ID="dev.frami.maki.nightly"; CLI="makisql-nightly" ;;
  *) usage ;;
esac
VERSION="$(sed -n 's/.*static let version = "\(.*\)"/\1/p' Sources/DBCore/AppIdentity.swift)"
COMMIT="$(git rev-parse --short HEAD)"; [[ -z "$(git status --porcelain)" ]] || COMMIT="$COMMIT-dirty"

# Resolve the identity first: failing after a long build would be a waste.
IDENTITY="-"; TEAM=""; PREVIOUS_TEAM=""
if [[ $ADHOC -eq 0 ]]; then
  for app in "$HOME/Applications/$NAME.app" "/Applications/$NAME.app" "dist/$CHANNEL/$NAME.app"; do
    [[ -n "$PREVIOUS_TEAM" ]] || PREVIOUS_TEAM="$(team_of_app "$app" "$BUNDLE_ID")"
  done
  IDENTITY="${CODESIGN_IDENTITY:-}"
  if [[ -z "$IDENTITY" ]]; then IDENTITY="$(choose_certificate "${CODESIGN_TEAM:-$PREVIOUS_TEAM}" "$CHANNEL")"; fi
fi

echo "Building $NAME $VERSION ($COMMIT)"
case "${BUILDER:-swiftpm}" in
  swiftpm)
    scripts/rust.sh
    export MAKISQL_CHANNEL="$CHANNEL"; build=(-c release --scratch-path ".build/app-$CHANNEL")
    swift build "${build[@]}" --product Maki; swift build "${build[@]}" --product makisql
    BIN="$(swift build "${build[@]}" --show-bin-path)" ;;
  swiftc)
    export DEV_CONFIG=release DEV_CHANNEL="$CHANNEL" DEV_OUT="${DEV_OUT:-.build/app-swiftc}"
    scripts/dev.sh build Maki makisql
    BIN="$DEV_OUT/release"; [[ "$CHANNEL" = prod ]] || BIN="$BIN-$CHANNEL" ;;
  *) usage ;;
esac
[[ "$("$BIN/makisql" --version)" == "$CLI $VERSION"* ]] || fail "the built CLI does not belong to the $CHANNEL channel"

APP="dist/$CHANNEL/$NAME.app"
ICON="Resources/AppIcon-$CHANNEL.icns"; [[ -f "$ICON" ]] || fail "missing $ICON"
rm -rf "$APP"; mkdir -p "$APP/Contents/"{MacOS,Helpers,Resources}
cp "$BIN/Maki" "$APP/Contents/MacOS/Maki"
cp "$BIN/makisql" "$APP/Contents/Helpers/$CLI"
cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
# The licenses ask for it.
cp LICENSE THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>Maki</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$NAME</string>
  <key>CFBundleDisplayName</key><string>$NAME</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$(date -u +%Y%m%d.%H%M)</string>
  <key>DBGitCommit</key><string>$COMMIT</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSMultipleInstancesProhibited</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>$NAME connects to the database servers you add.</string>
</dict>
</plist>
PLIST
plutil -lint -s "$APP/Contents/Info.plist"

sign() { # path identifier
  local args=(--force --options runtime --identifier "$2" --sign "$IDENTITY")
  if [[ $ADHOC -eq 1 ]]; then args+=(--timestamp=none)
  else
    # Pin the identity to bundle id + team instead of the certificate, so that renewing it or moving from
    # Apple Development to Developer ID does not make the Keychain ask again.
    args+=(-r="designated => identifier \"$2\" and anchor apple generic and certificate leaf[subject.OU] = \"$TEAM\"")
    [[ "$IS_DEVELOPER_ID" = 1 ]] && args+=(--timestamp) || args+=(--timestamp=none)
  fi
  codesign "${args[@]}" "$1"
}
if [[ $ADHOC -eq 0 ]]; then
  # A throwaway signature is the reliable way to read the team of whichever identity was chosen.
  probe="$(mktemp -d)/probe"; cp "$BIN/makisql" "$probe"
  codesign --force --timestamp=none --sign "$IDENTITY" "$probe" 2>/dev/null || fail "cannot sign with $IDENTITY"
  info="$(codesign -dvv "$probe" 2>&1)"; rm -r "$(dirname "$probe")"
  TEAM="$(sed -n 's/^TeamIdentifier=//p' <<<"$info")"
  [[ "$TEAM" =~ ^[A-Z0-9]{10}$ ]] || fail "$IDENTITY has no Apple team; the Keychain would ask after every rebuild"
  IS_DEVELOPER_ID=0; [[ "$info" == *"Authority=Developer ID Application"* ]] && IS_DEVELOPER_ID=1
fi
sign "$APP/Contents/Helpers/$CLI" "$BUNDLE_ID.cli"
sign "$APP" "$BUNDLE_ID"
codesign --verify --strict --deep "$APP"

echo "Built $APP"
if [[ $ADHOC -eq 1 ]]; then echo "warning: ad-hoc signature; macOS will ask for your password the first time each build reads the Keychain" >&2
else echo "Signed by team $TEAM"; fi
if [[ $ADHOC -eq 0 && -n "$PREVIOUS_TEAM" && "$PREVIOUS_TEAM" != "$TEAM" ]]; then
  echo "warning: the app that you had was signed by team $PREVIOUS_TEAM; macOS will ask for your password once" >&2
fi
