#!/bin/bash
# Archive + upload to TestFlight. Usage: scripts/ship.sh <build-number>
# The household's cameras come from an xcconfig kept outside this public repo.
# Never run `xcodegen generate` here: it wipes the signing team from the project.
set -e
BUILD=${1:?build number}
HOUSE=${CRIB_HOUSE:-$HOME/.config/cribsight/house.xcconfig}
[ -f "$HOUSE" ] || { echo "ABORT: no house setup at $HOUSE"; exit 1; }
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
XB="$DEVELOPER_DIR/usr/bin/xcodebuild"
cd "$(dirname "$0")/.."
sed -i '' "s/CURRENT_PROJECT_VERSION = [0-9]*;/CURRENT_PROJECT_VERSION = $BUILD;/" Cribsight.xcodeproj/project.pbxproj
sed -i '' "s/CURRENT_PROJECT_VERSION: \"[0-9]*\"/CURRENT_PROJECT_VERSION: \"$BUILD\"/" project.yml
ARCH="build/Cribsight$BUILD.xcarchive"; LOG="build/ship$BUILD.log"; mkdir -p build
echo "=== ARCHIVE build $BUILD ==="
rm -rf "${ARCH:?}"
"$XB" archive -project Cribsight.xcodeproj -scheme Cribsight -configuration Release \
  -destination "generic/platform=iOS" -xcconfig "$HOUSE" \
  -archivePath "$ARCH" -allowProvisioningUpdates > "$LOG" 2>&1 || true
grep -E "error:|ARCHIVE SUCCEEDED|ARCHIVE FAILED" "$LOG" | sort -u | head -20
grep -q "ARCHIVE SUCCEEDED" "$LOG" || { echo "ABORT: the archive failed"; exit 1; }
PL="$ARCH/Products/Applications/Cribsight.app/Info.plist"
GOT=$(plutil -extract CFBundleVersion raw "$PL")
[ "$GOT" = "$BUILD" ] || { echo "ABORT: archive has build '$GOT', expected $BUILD"; exit 1; }
for key in CribHost CribBabyStream CribKidStream; do
  [ -n "$(plutil -extract $key raw "$PL")" ] || { echo "ABORT: $key is empty in the archive"; exit 1; }
done
echo "=== EXPORT + UPLOAD ==="
"$XB" -exportArchive -archivePath "$ARCH" -exportOptionsPlist scripts/ExportOptions.plist \
  -exportPath "build/export$BUILD" -allowProvisioningUpdates >> "$LOG" 2>&1 || true
grep -iE "ITMS|Upload succeeded|EXPORT SUCCEEDED|EXPORT FAILED|error:|missing|app record" "$LOG" | sort -u | head -20
