#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
swiftc -parse-as-library \
  sloosh/Sources/UI/Shared/GalleryTopClearance.swift \
  Tests/GalleryTopClearanceTests.swift \
  -o "$test_dir/gallery-layout-tests"
"$test_dir/gallery-layout-tests"

swiftc -parse-as-library \
  sloosh/Sources/UI/Shared/GalleryScrollEdgeVisibility.swift \
  Tests/GalleryScrollEdgeVisibilityTests.swift \
  -o "$test_dir/gallery-edge-visibility-tests"
"$test_dir/gallery-edge-visibility-tests"
