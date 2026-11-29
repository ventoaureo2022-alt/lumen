#!/usr/bin/env bash
# Compiles the LUMEN pure logic (the exact files the iOS target compiles) into a host
# binary and runs deterministic offline tests against the captured fixtures.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SOURCES=(
  "ios/Lumen/Core/LumenModels.swift"
  "ios/Lumen/Core/LumenJSON.swift"
  "ios/Lumen/Core/LumenFormat.swift"
  "ios/Lumen/Core/LumenDiag.swift"
  "ios/Lumen/Core/LumenStore.swift"
  "ios/Lumen/Net/LumenHTTP.swift"
  "ios/Lumen/Net/LumenPlayerParser.swift"
  "ios/Lumen/Net/LumenFeedParser.swift"
  "ios/Lumen/Net/LumenRSS.swift"
  "ios/Lumen/Media/LumenHLSRewriter.swift"
  "ios/Lumen/Media/LumenPlaylistServer.swift"
  "ios/Lumen/Media/LumenItemBuilder.swift"
)

for source in "${SOURCES[@]}"; do
  if [ ! -f "$source" ]; then
    echo "HOST_TESTS=FAIL falta el fuente $source"
    exit 1
  fi
done

echo "compilando host tests (${#SOURCES[@]} fuentes + harness)"
swiftc -O "${SOURCES[@]}" "tests/HostTests/main.swift" -o /tmp/lumen_host_tests

LUMEN_FIXTURES="$ROOT/tests/Fixtures" /tmp/lumen_host_tests
