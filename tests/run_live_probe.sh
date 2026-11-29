#!/usr/bin/env bash
# Live probe: extracts a real stream from YouTube, rewrites the HLS master and plays it
# with AVPlayer on the CI host. Non-gating in the workflow (network/geoblock variance),
# but the log is the honest evidence that the native pipeline works end to end.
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
  "ios/Lumen/Net/LumenInnerTube.swift"
  "ios/Lumen/Media/LumenHLSRewriter.swift"
  "ios/Lumen/Media/LumenPlaylistServer.swift"
  "ios/Lumen/Media/LumenItemBuilder.swift"
)

for source in "${SOURCES[@]}"; do
  if [ ! -f "$source" ]; then
    echo "LIVE_PROBE=FAIL falta el fuente $source"
    exit 1
  fi
done

echo "compilando live probe (${#SOURCES[@]} fuentes + harness)"
swiftc -O "${SOURCES[@]}" "tests/LiveProbe/main.swift" -o /tmp/lumen_live_probe

set +e
/tmp/lumen_live_probe
STATUS=$?
set -e
echo "live_probe_exit=$STATUS"
exit $STATUS
