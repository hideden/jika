#!/bin/sh
# Optional. Copies only mac/ and shared/ from a trusted JIKA checkout for the test.
set -eu
if [ "$#" -ne 1 ] || [ ! -d "$1/mac/JIKA.xcodeproj" ] || [ ! -f "$1/shared/JIKA/PairingIdentity.swift" ]; then
  echo "usage: sh tools/test-mac.sh /path/to/jika" >&2
  exit 2
fi
source_root=$(cd "$1" && pwd -P)
service=$(cd "$(dirname "$0")/.." && pwd -P)
if [ ! -d "$service/node_modules/miniflare" ]; then
  echo "Run npm ci in the server directory first" >&2
  exit 2
fi
node_path=$(command -v node)
sandbox_dir=$(mktemp -d "${TMPDIR:-/tmp}/jika-interop.XXXXXXXX")
cd "$sandbox_dir"
sandbox_dir=$(pwd -P)
printf 'Isolated JIKA test copy and build products in %s\n' "$sandbox_dir"
rsync -aL --exclude Build --exclude .DS_Store --exclude DerivedData --exclude xcuserdata \
  --exclude '*.p8' --exclude '*.pem' --exclude '*.key' --exclude '*.p12' \
  "$source_root/mac" "$source_root/shared" "$sandbox_dir/"
ln -s "$node_path" "$sandbox_dir/test-node"
ln -s "$service" "$sandbox_dir/jika-signaling"
cp "$service"/examples/*.swift mac/JIKATests/
xcodebuild -project mac/JIKA.xcodeproj -scheme JIKA -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$sandbox_dir/DerivedData" -resultBundlePath "$sandbox_dir/Interop.xcresult" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS= -parallel-testing-enabled NO -quiet \
  -only-testing:JIKATests/SignalingInteropTests test
xcrun xcresulttool get test-results summary --path "$sandbox_dir/Interop.xcresult"
