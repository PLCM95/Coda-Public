#!/usr/bin/env bash
# build-unsigned-ipa.sh — the one unsigned-IPA build every CI runs.
#
# CircleCI, Codemagic and GitHub Actions differ only in runner, Xcode pin
# and artifact upload; the build itself (configure, resolve, build,
# package, verify) lives here so the three cannot drift apart again.
#
# Usage:
#   Scripts/build-unsigned-ipa.sh [--derived-data DIR] [--output-dir DIR]
#                                 [--log FILE]
# Defaults: build/DerivedData, build/, build/xcodebuild.log (repo-relative).
#
# The IPA is named Coda-unsigned-<short-sha>.ipa after the commit being
# built (CODA_IPA_NAME overrides, for the release workflow's versioned
# name; MARKETING_VERSION / CURRENT_PROJECT_VERSION pass through).
# built, and the app inside is verified before packaging: bundle id,
# Live Activity extension, NSSupportsLiveActivities, minimum OS, icon
# asset catalog, and no signature/provisioning left in the zip. A build
# of the wrong commit or a broken package fails here, not on the phone.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

DERIVED_DATA="build/DerivedData"
OUTPUT_DIR="build"
LOG_FILE="build/xcodebuild.log"
while [ $# -gt 0 ]; do
  case "$1" in
    --derived-data) DERIVED_DATA="$2"; shift 2 ;;
    --output-dir) OUTPUT_DIR="$2"; shift 2 ;;
    --log) LOG_FILE="$2"; shift 2 ;;
    -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "error: unknown argument '$1'" >&2; exit 2 ;;
  esac
done

# The commit being built, from whichever CI (or a local checkout) knows it.
COMMIT_SHA="${CIRCLE_SHA1:-${CM_COMMIT:-${GITHUB_SHA:-}}}"
if [ -z "$COMMIT_SHA" ] && command -v git >/dev/null 2>&1; then
  COMMIT_SHA="$(git rev-parse HEAD 2>/dev/null || true)"
fi
SHORT_SHA="${COMMIT_SHA:0:7}"
if [ -z "$SHORT_SHA" ]; then
  echo "error: cannot determine the commit being built" >&2
  exit 1
fi
echo "Building commit $COMMIT_SHA"

xcodebuild -version
swift --version

# CarPlay off, always: the entitlement is restricted and no CI signs.
bash Scripts/configure-ios.sh

mkdir -p "$OUTPUT_DIR" "$(dirname "$LOG_FILE")"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
xcodebuild -resolvePackageDependencies \
  -workspace ios/CodaIOS.xcworkspace \
  -scheme CodaIOS \
  -derivedDataPath "$DERIVED_DATA"

xcodebuild build \
  -workspace ios/CodaIOS.xcworkspace \
  -scheme CodaIOS \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  COMPILER_INDEX_STORE_ENABLE=NO \
  ${MARKETING_VERSION:+MARKETING_VERSION="$MARKETING_VERSION"} \
  ${CURRENT_PROJECT_VERSION:+CURRENT_PROJECT_VERSION="$CURRENT_PROJECT_VERSION"} \
  2>&1 | tee "$LOG_FILE"

APP="$DERIVED_DATA/Build/Products/Release-iphoneos/CodaIOS.app"

# --- Verify the app before it becomes an IPA -------------------------------
fail() { echo "error: $1" >&2; exit 1; }
PLISTBUDDY=/usr/libexec/PlistBuddy
plist() { "$PLISTBUDDY" -c "Print :$1" "$APP/Info.plist" 2>/dev/null || true; }

[ -d "$APP" ] || fail "app not found at $APP"
[ -f "$APP/CodaIOS" ] || fail "app executable missing"
[ -d "$APP/PlugIns/CodaLiveActivity.appex" ] || fail "Live Activity extension missing"
[ -f "$APP/Assets.car" ] || fail "asset catalog (icon) missing"
source Scripts/app-identity.sh
[ "$(plist CFBundleIdentifier)" = "$BUNDLE_ID" ] \
  || fail "unexpected bundle id: $(plist CFBundleIdentifier)"
APPEX_ID="$("$PLISTBUDDY" -c "Print :CFBundleIdentifier" \
  "$APP/PlugIns/CodaLiveActivity.appex/Info.plist" 2>/dev/null || true)"
[ "$APPEX_ID" = "$BUNDLE_ID.liveactivity" ] \
  || fail "unexpected Live Activity bundle id: $APPEX_ID"
[ -z "$(plist UISupportsCarPlay)" ] || fail "CarPlay overlay leaked into the build"
[ "$(plist NSSupportsLiveActivities)" = "true" ] \
  || fail "NSSupportsLiveActivities is not true"
[ "$(plist MinimumOSVersion)" = "26.0" ] \
  || fail "unexpected MinimumOSVersion: $(plist MinimumOSVersion)"

# --- Package ---------------------------------------------------------------
IPA_NAME="${CODA_IPA_NAME:-Coda-unsigned-$SHORT_SHA.ipa}"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"
rm -rf "$STAGE/Payload/CodaIOS.app/_CodeSignature"
rm -f "$STAGE/Payload/CodaIOS.app/embedded.mobileprovision"
rm -f "$OUTPUT_DIR/$IPA_NAME"
(cd "$STAGE" && zip -qry "$OUTPUT_DIR/$IPA_NAME" Payload)

# The zip itself: right layout, and nothing signed left inside.
LISTING="$(unzip -l "$OUTPUT_DIR/$IPA_NAME")"
echo "$LISTING" | grep -q "Payload/CodaIOS.app/CodaIOS" \
  || fail "IPA does not contain Payload/CodaIOS.app/CodaIOS"
echo "$LISTING" | grep -q "Payload/CodaIOS.app/PlugIns/CodaLiveActivity.appex/" \
  || fail "IPA does not contain the Live Activity extension"
if echo "$LISTING" | grep -q "_CodeSignature\|embedded.mobileprovision"; then
  fail "IPA still contains a signature or provisioning profile"
fi

# Sidecars beside the IPA (never inside it): exact path for CI upload
# steps, and the checksum the downloader can verify.
echo "$OUTPUT_DIR/$IPA_NAME" > "$OUTPUT_DIR/ipa-path.txt"
(cd "$OUTPUT_DIR" && shasum -a 256 "$IPA_NAME" > "$IPA_NAME.sha256")
# A clean directory holding only the deliverables, for CI artifact steps
# that take a directory but no glob (CircleCI store_artifacts).
rm -rf "$OUTPUT_DIR/artifacts"
mkdir -p "$OUTPUT_DIR/artifacts"
cp "$OUTPUT_DIR/$IPA_NAME" "$OUTPUT_DIR/$IPA_NAME.sha256" "$OUTPUT_DIR/artifacts/"
ls -lh "$OUTPUT_DIR/$IPA_NAME"
echo "$LISTING" | head -n 50
echo "IPA: $OUTPUT_DIR/$IPA_NAME (commit $SHORT_SHA)"
