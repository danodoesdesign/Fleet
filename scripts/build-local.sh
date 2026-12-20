#!/bin/sh
# Build a local development bundle without installing or launching it.
set -eu
cd "$(dirname "$0")/.."
sh scripts/check-barkit.sh
build_product() {
    swift build --disable-automatic-resolution --product "$1"
}
build_product DeviceFleet
build_product DeviceFleetCLI
build_product DeviceFleetMCP
bin=$(swift build --disable-automatic-resolution --show-bin-path)
app="build/Fleet.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp "Resources/Info.plist" "$contents/Info.plist"
cp "$bin/DeviceFleet" "$contents/MacOS/DeviceFleet"
mkdir -p "$contents/Helpers"
cp "$bin/DeviceFleetCLI" "$contents/Helpers/DeviceFleetCLI"
cp "$bin/DeviceFleetMCP" "$contents/Helpers/DeviceFleetMCP"
printf 'Built %s\n' "$app"
