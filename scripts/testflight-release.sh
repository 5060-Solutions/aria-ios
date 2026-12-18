#!/usr/bin/env bash
# One command from source to TestFlight: build the core, generate the project,
# archive a signed Release build and upload it to App Store Connect.
#
# Usage:
#   scripts/testflight-release.sh [--core ../aria-mobile-core] [--skip-core] [--dry-run]
#
# Official Aria builds require ARIA_MOBILE_STORE_TOOLS (see README).
# --skip-core checks and reuses the store project for these exact inputs.
# The archive is signed automatically (development signing, driven by an App
# Store Connect API key). The export for the App Store is signed with the team's
# Apple Distribution certificate, which must be in the login keychain, and the
# App Store profiles for the app, its extension, the embedded watch app and the
# watch widget, which must be installed
# (~/Library/Developer/Xcode/UserData/Provisioning Profiles). Cloud-managed
# signing would need an Admin-role key, which this does not use. The profile
# names default to "Aria iOS App Store", "Aria iOS Hold Activity App Store",
# "Aria iOS Watch App Store" and "Aria iOS Watch Widgets App Store".
# Configure the key once in ~/.config/aria/app-store/api.env:
#
#   ARIA_ASC_KEY_ID=ABC123XYZ9          # the key's ID
#   ARIA_ASC_ISSUER_ID=69a6de7e-...     # Users and Access > Integrations
#   ARIA_ASC_KEY=~/.config/aria/app-store/AuthKey_ABC123XYZ9.p8
#   ARIA_APPLE_TEAM=6CF5T9S4B7          # optional; this is the default
#   ARIA_APP_PROFILE="Aria iOS App Store"                  # optional
#   ARIA_EXT_PROFILE="Aria iOS Hold Activity App Store"    # optional
#   ARIA_WATCH_PROFILE="Aria iOS Watch App Store"          # optional
#   ARIA_WATCH_WIDGET_PROFILE="Aria iOS Watch Widgets App Store"  # optional
#
# The version follows the tag on HEAD, as on Android:
#   no release tag     -> MARKETING_VERSION from project.yml
#   v1.2.0-beta.3      -> 1.2.0
#   v1.2.0             -> 1.2.0
# The build number is the UTC time (yymmddHHMM), so every upload is higher than
# the last without asking App Store Connect. Every upload lands in TestFlight;
# internal testers get it automatically once processing finishes, and an App
# Store submission is made from App Store Connect.

set -euo pipefail
cd "$(dirname "$0")/.."

CORE_DIR="../aria-mobile-core"
SKIP_CORE=0
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --core) CORE_DIR="$2"; shift 2 ;;
    --skip-core) SKIP_CORE=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) sed -n 2,29p "$0"; exit 0 ;;
    *) echo "testflight: unknown option $1" >&2; exit 2 ;;
  esac
done

CONF="$HOME/.config/aria/app-store/api.env"
if [ -f "$CONF" ]; then
  set -a
  # shellcheck disable=SC1090
  . "$CONF"
  set +a
fi
TEAM="${ARIA_APPLE_TEAM:-6CF5T9S4B7}"
APP_PROFILE="${ARIA_APP_PROFILE:-Aria iOS App Store}"
EXT_PROFILE="${ARIA_EXT_PROFILE:-Aria iOS Hold Activity App Store}"
WATCH_PROFILE="${ARIA_WATCH_PROFILE:-Aria iOS Watch App Store}"
WATCH_WIDGET_PROFILE="${ARIA_WATCH_WIDGET_PROFILE:-Aria iOS Watch Widgets App Store}"
APP_ID=$(sed -n 's/^ *PRODUCT_BUNDLE_IDENTIFIER: *\([A-Za-z0-9.-]*\).*/\1/p' project.yml | head -1)
KEY="${ARIA_ASC_KEY:-}"
KEY="${KEY/#\~/$HOME}"
for v in ARIA_ASC_KEY_ID ARIA_ASC_ISSUER_ID; do
  [ -n "${!v:-}" ] || { echo "testflight: $v is not set (see $CONF)" >&2; exit 1; }
done
[ -f "$KEY" ] || { echo "testflight: no App Store Connect key at '$KEY' (ARIA_ASC_KEY)" >&2; exit 1; }
for tool in xcodebuild xcodegen; do
  command -v "$tool" >/dev/null || { echo "testflight: $tool is required" >&2; exit 1; }
done

VERSION=$(sed -n 's/^ *MARKETING_VERSION: *"\{0,1\}\([0-9.]*\)"\{0,1\}.*/\1/p' project.yml | head -1)
TAG=$(git tag --points-at HEAD | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+(-beta\.[0-9]+)?$' | sort -V | tail -1 || true)
if [ -n "$TAG" ]; then
  VERSION="${TAG#v}"; VERSION="${VERSION%%-*}"
fi
BUILD=$(date -u +%y%m%d%H%M)
SHA=$(git rev-parse --short HEAD)
echo "testflight: $VERSION ($BUILD) from $SHA, team $TEAM (${TAG:-no release tag})"

AUTH=(-allowProvisioningUpdates
      -authenticationKeyPath "$KEY"
      -authenticationKeyID "$ARIA_ASC_KEY_ID"
      -authenticationKeyIssuerID "$ARIA_ASC_ISSUER_ID")

if [ "$DRY_RUN" -eq 1 ]; then
  echo "testflight: dry run, stopping before the build"
  exit 0
fi

OUT="$PWD/build/testflight/$BUILD"
if [ "$APP_ID" = com.solutions5060.aria.ios ]; then
  TOOLS="${ARIA_MOBILE_STORE_TOOLS:-}"
  if [[ "$TOOLS" != /* || ! -f "$TOOLS/mobile_package.py" || ! -f "$TOOLS/mobile_verify.py" ]]; then
    echo "testflight: set ARIA_MOBILE_STORE_TOOLS to the trusted store scripts directory. The standard project omits AI Voice." >&2
    exit 1
  fi
  args=(ios --core "$CORE_DIR" --app "$PWD")
  if [ "$SKIP_CORE" -eq 1 ]; then
    args+=(--reuse)
  fi
  python3 "$TOOLS/mobile_package.py" "${args[@]}"
  cd "$TOOLS/../target/mobile-package/aria-ios"
else
  if [ "$SKIP_CORE" -eq 0 ]; then
    RUST_DIR="$CORE_DIR" ./build-rust.sh release
  fi
  xcodegen generate --quiet
fi

mkdir -p "$OUT"
xcodebuild -quiet \
  -project AriaSoftphone.xcodeproj -scheme AriaSoftphone -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$OUT/Aria.xcarchive" \
  DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Automatic \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" \
  "${AUTH[@]}" archive

# The export destination is upload. Check the archived app before Xcode
# contacts App Store Connect for distribution.
if [ "$APP_ID" = com.solutions5060.aria.ios ]; then
  python3 "$TOOLS/mobile_verify.py" "$OUT/Aria.xcarchive" --ios-version "$VERSION" --ios-build "$BUILD"
fi

cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Apple Distribution</string>
  <key>provisioningProfiles</key>
  <dict>
    <key>$APP_ID</key><string>$APP_PROFILE</string>
    <key>$APP_ID.holdactivity</key><string>$EXT_PROFILE</string>
    <key>$APP_ID.watchkitapp</key><string>$WATCH_PROFILE</string>
    <key>$APP_ID.watchkitapp.widgets</key><string>$WATCH_WIDGET_PROFILE</string>
  </dict>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
PLIST

xcodebuild -quiet -exportArchive \
  -archivePath "$OUT/Aria.xcarchive" -exportOptionsPlist "$OUT/ExportOptions.plist" \
  -exportPath "$OUT/export" "${AUTH[@]}"

echo "testflight: $VERSION ($BUILD) uploaded; it appears in TestFlight once Apple finishes processing"
