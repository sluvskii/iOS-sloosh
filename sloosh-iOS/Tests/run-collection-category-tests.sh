#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
swiftc -parse-as-library \
  sloosh/Sources/UI/Shared/MediaCollectionCategory.swift \
  Tests/MediaCollectionCategoryTests.swift \
  -o "$test_dir/collection-category-tests"
"$test_dir/collection-category-tests"
