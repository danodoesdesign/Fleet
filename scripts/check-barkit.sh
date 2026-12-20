#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
manifest="$PWD/scripts/BarKit.sha256"
cd ../BarKit
export LC_ALL=C
expected=$(cut -c 67- "$manifest")
actual=$(printf '%s\n' Package.swift && find Sources -name '*.swift' -print | sort)
if [ "$actual" != "$expected" ]; then
    echo "The adjacent BarKit source list differs from the expected version." >&2
    exit 1
fi
shasum -a 256 --quiet --check "$manifest"
