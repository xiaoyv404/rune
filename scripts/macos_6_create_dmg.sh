#!/usr/bin/env sh
set -eu

cd "$(dirname "$0")/../temp_macos"
name="Rune${REF_NAME:+-$REF_NAME}-macOS"

create_image() {
  create-dmg \
    --format ULMO \
    --volname "$1" \
    --window-pos 200 120 \
    --window-size 800 450 \
    --icon-size 100 \
    --app-drop-link 600 185 \
    "$1.dmg" "$2"
}

check_arch() {
  actual=$(xcrun lipo -archs "$1")
  if [ "$actual" != "$2" ]; then
    echo "Expected only $2 in $1, found $actual" >&2
    exit 1
  fi
}

# Keep the original app, DMG name and Steam ZIP universal. Each Mach-O slice
# is signed independently; copying it intact preserves its notarized identity.
for arch in arm64 x86_64; do
  mkdir "$arch"
  app="$arch/Rune.app"
  /usr/bin/ditto --arch "$arch" Rune.app "$app"

  # ditto can silently omit incompatible binaries. Check the runner and
  # each framework from the source bundle, not just the files it copied.
  check_arch "$app/Contents/MacOS/Rune" "$arch"
  for framework in Rune.app/Contents/Frameworks/*.framework; do
    check_arch "$arch/$framework/$(basename "$framework" .framework)" "$arch"
  done
  /usr/bin/codesign --verify --deep --strict "$app"
  xcrun stapler validate "$app"
done

create_image "$name" Rune.app
for arch in arm64 x86_64; do
  create_image "$name-$arch" "$arch/Rune.app"
done
