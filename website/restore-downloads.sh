#!/bin/sh
set -eu

cd "$(dirname "$0")"
mkdir -p dist/downloads
staging=$(mktemp -d "${TMPDIR:-/tmp}/jika-download.XXXXXXXX")
download=$staging/archive.zip
trap 'rm -f "$download" && rmdir "$staging"' EXIT

while read -r digest filename; do
    target="dist/downloads/$filename"
    candidate=$target
    if [ ! -f "$target" ]; then
        candidate=$download
        curl --fail --silent --show-error --location --retry 2 \
            "https://jika.hideden.dev/downloads/$filename" --output "$candidate"
    fi

    if ! printf '%s  %s\n' "$digest" "$candidate" | shasum -a 256 -c - >/dev/null; then
        echo "SHA-256 mismatch for $filename" >&2
        exit 1
    fi
    if [ "$candidate" = "$download" ]; then
        mv "$candidate" "$target"
    fi
    echo "Verified $filename"
done < downloads.sha256
