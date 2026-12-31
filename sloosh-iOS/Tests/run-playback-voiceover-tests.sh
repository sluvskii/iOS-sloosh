#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
swiftc -parse-as-library -target "$(uname -m)-apple-macosx15.0" \
  sloosh/Sources/Data/Models/AllohaTranslationPolicy.swift \
  sloosh/Sources/Data/Models/CollapsModels.swift \
  sloosh/Sources/Data/Models/PlaybackSubtitle.swift \
  sloosh/Sources/Data/Repositories/AllohaRuntimeParser.swift \
  sloosh/Sources/Data/Repositories/CollapsParser.swift \
  sloosh/Sources/Data/Repositories/PlaybackHlsRewriter.swift \
  sloosh/Sources/Data/Repositories/HlsListenerState.swift \
  sloosh/Sources/Data/Repositories/HlsSegmentShield.swift \
  sloosh/Sources/UI/Player/Controls/PlayerScrubSession.swift \
  Tests/PlaybackVoiceoverAndAdTests.swift \
  -o "$test_dir/playback-voiceover-tests"
"$test_dir/playback-voiceover-tests"

# Run the shared redirect policy against inert URLRequest fixtures.
swiftc -parse-as-library -target "$(uname -m)-apple-macosx15.0" \
  sloosh/Sources/Data/Repositories/MediaRedirectPolicy.swift \
  Tests/MediaRedirectPolicyTests.swift \
  -o "$test_dir/media-redirect-tests"
"$test_dir/media-redirect-tests"
