#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
swiftc -parse-as-library \
  sloosh/Sources/UI/Shared/ClipPlaybackEligibility.swift \
  sloosh/Sources/UI/Shared/PlaybackFocus.swift \
  Tests/ClipPlaybackPolicyTests.swift \
  -o "$test_dir/clip-playback-tests"
"$test_dir/clip-playback-tests"

swiftc -parse-as-library \
  sloosh/Sources/Data/Models/AllohaTranslationPolicy.swift \
  sloosh/Sources/Data/Models/PlaybackSubtitle.swift \
  sloosh/Sources/Data/Repositories/AllohaRuntimeParser.swift \
  sloosh/Sources/Data/Repositories/PlaybackHlsRewriter.swift \
  sloosh/Sources/UI/Shared/ClipPlaybackPolicy.swift \
  Tests/ClipStreamPolicyTests.swift \
  -o "$test_dir/clip-stream-tests"
"$test_dir/clip-stream-tests"

swiftc -parse-as-library \
  sloosh/Sources/Data/Repositories/HlsProxyTransport.swift \
  Tests/HlsProxyTransportTests.swift \
  -o "$test_dir/proxy-transport-tests"
"$test_dir/proxy-transport-tests"

swiftc -parse-as-library \
  sloosh/Sources/UI/Shared/ClipPlaybackPolicy.swift \
  sloosh/Sources/UI/Shared/ClipStartupRace.swift \
  Tests/ClipStartupRaceTests.swift \
  -o "$test_dir/clip-startup-tests"
"$test_dir/clip-startup-tests"

swiftc -parse-as-library \
  sloosh/Sources/Data/Repositories/ClipMediaCache.swift \
  Tests/ClipMediaCacheTests.swift \
  -o "$test_dir/clip-cache-tests"
"$test_dir/clip-cache-tests"
