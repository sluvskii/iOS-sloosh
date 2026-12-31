#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
swiftc -parse-as-library -target "$(uname -m)-apple-macosx15.0" \
  sloosh/Sources/Data/Network/AppIntelligencePolicy.swift \
  sloosh/Sources/UI/Shared/ToastPolicy.swift \
  sloosh/Sources/UI/Shared/SnowfallPolicy.swift \
  sloosh/Sources/UI/Shared/SnowfallSpriteImages.swift \
  Tests/SnowfallTests.swift \
  Tests/AppIntelligenceAndToastTests.swift \
  -o "$test_dir/app-intelligence-tests"
"$test_dir/app-intelligence-tests"
