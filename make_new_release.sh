#!/bin/bash
set -euo pipefail

# Reuse an existing good DMG as a template and replace the app

strip_quotes() {
    local s="$1"
    s="${s%\"}"; s="${s#\"}"
    s="${s%\'}"; s="${s#\'}"
    printf '%s' "$s"
}

read -p "Enter the path to the exported Nostur.app: " target_path
target_path=$(strip_quotes "$target_path")
if [ ! -d "$target_path" ]; then
    echo "Error: Directory '$target_path' does not exist"
    exit 1
fi

read -p "Enter the version number (e.g., 1.18.1): " version

read -p "Enter the path to an existing good Nostur DMG (template): " template_dmg
template_dmg=$(strip_quotes "$template_dmg")
if [ ! -f "$template_dmg" ]; then
    echo "Error: Template DMG '$template_dmg' does not exist"
    exit 1
fi

cd "$target_path" || exit 1

echo "Creating DMG from template..."

dmg_final="Nostur-${version}.dmg"
work_dir=$(mktemp -d)
mount_point="$work_dir/mount"

mkdir -p "$mount_point"

# Mount the template DMG read-only
hdiutil attach "$template_dmg" -mountpoint "$mount_point" -readonly

# Copy everything except the old app
mkdir -p "$work_dir/src"
cp -R "$mount_point"/. "$work_dir/src/" 2>/dev/null || true
rm -rf "$work_dir/src/Nostur.app"

# Unmount template
hdiutil detach "$mount_point"

# Put the new app in place
cp -R "Nostur.app" "$work_dir/src/"

# Create the new DMG from the prepared folder
hdiutil create -volname "Nostur" \
  -srcfolder "$work_dir/src" \
  -ov -format UDZO \
  "$dmg_final"

# Cleanup
rm -rf "$work_dir"

echo "Submitting to notarytool..."
xcrun notarytool submit "$dmg_final" --keychain-profile "Nostur" --wait

echo "Stapling DMG..."
xcrun stapler staple "$dmg_final"

echo "Validating DMG..."
xcrun stapler validate "$dmg_final"

echo "Done: $dmg_final"