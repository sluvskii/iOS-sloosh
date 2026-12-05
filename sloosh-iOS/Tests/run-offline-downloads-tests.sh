#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
swiftc -parse-as-library -target "$(uname -m)-apple-macosx15.0" \
  -framework AVFoundation \
  -framework CoreMedia \
  sloosh/Sources/Data/Models/AllohaTranslationPolicy.swift \
  sloosh/Sources/Data/Models/CollapsModels.swift \
  sloosh/Sources/Data/Models/PlaybackSubtitle.swift \
  sloosh/Sources/Data/Repositories/PlaybackHlsRewriter.swift \
  sloosh/Sources/Data/Repositories/HlsSegmentShield.swift \
  sloosh/Sources/Data/Repositories/HlsDownloadPlaylistParser.swift \
  sloosh/Sources/Data/Repositories/DownloadManifest.swift \
  sloosh/Sources/Data/Repositories/OfflineMediaRemuxer.swift \
  Tests/OfflineDownloadsTests.swift \
  -o "$test_dir/offline-downloads-tests"
"$test_dir/offline-downloads-tests"
